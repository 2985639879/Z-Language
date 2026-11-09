//! AST monomorphization: deep-clone a generic function body with its type
//! parameters substituted by concrete type references (RFC-0004, §5.4).
//!
//! OWNER: frontend teammate. Contract: `ast.zig` / `types.zig`.
//!
//! The clone lives in the compiler arena and is immutable afterwards; the
//! checker re-checks the clone (with no substitution context) so that every
//! monomorphization has its own AST nodes -> own `Program.expr_types` entries.
//!
//! Design notes:
//!  * `Env.typeRef(t)` substitutes every `named{name ∈ params, args == []}`
//!    with a **fresh deep clone** of the matching concrete type argument and
//!    recursively substitutes inside all composite type forms
//!    (`slice`/`many_ptr`/`array`/`inferred_array`/`optional`/`error_union`/
//!    `error_set_union`/`ptr`/`raw_ptr`/`func`/`named.args`).
//!  * `Env.structDecl(decl, new_name)` / `Env.enumDecl(decl, new_name)` clone a
//!    generic aggregate/enum (RFC-0005): field types and enum variant payloads
//!    are substituted, methods are cloned through `fnDecl` (so `T` inside method
//!    bodies is substituted too), `generics` is cleared, `kind`/`visibility`/
//!    `span` are preserved and the declaration is renamed. Generic enum
//!    declarations (`enum Maybe<T>`) are supported since contract v1.6.
//!  * RFC-0015 value parameters: `TypeRef.int_lit` is cloned as-is; a
//!    `TypeRef.array_param{ name }` whose `name` is in `params` with an
//!    `.int_lit` argument resolves to `TypeRef.array{ .len = value,
//!    .elem = substituted }`; otherwise it is cloned with its element
//!    substituted. No extra `Env` API is needed: value args are ordinary
//!    `*ast.TypeRef` (`.int_lit`) in the parallel `params`/`args` arrays.
//!  * RFC-0004 / M3-15 `Expr.comptime_block` is cloned too (its body block is
//!    walked with the normal `block()` deep clone, so type args inside are
//!    substituted like any other expression).
//!  * RFC-0009 nodes (M2-9a) are cloned as well: `Expr.scope_block` (body
//!    deep-cloned) and `Stmt.spawn_stmt` (callee expression cloned, `detach`
//!    flag preserved).
//!  * RFC-0007 AST fields are cloned too: `Expr.call.type_args` and
//!    `Expr.struct_init.type_args` (fresh `*ast.TypeRef` per element, with
//!    substitutions) and `Expr.builtin.type_arg` (`@sizeOf(T)`).
//!  * `Env.fnDecl(decl, new_name)` returns a completely fresh `ast.FnDecl`:
//!    every `Expr`/`Stmt`/`Block`/`Pattern`/`FieldInit`/`IfExpr`/`MatchExpr`
//!    node is newly allocated, `name = new_name`, `generics = &.{}`, and
//!    `params`/`ret`/body types are substituted. `visibility`, `is_extern`,
//!    `attrs` and `span` are preserved.
//!  * The input AST is never mutated and owns no memory of the clone. The only
//!    values shared with the input are immutable `[]const u8` slices (names,
//!    literal text, decoded string bytes) and `Span` structs; AST *nodes* and
//!    node arrays are never aliased.
//!  * Allocation failure is reported as Zig errors (the caller typically uses
//!    an arena allocator, so no manual freeing is needed).

const std = @import("std");
const ast = @import("ast.zig");

/// The clone only ever fails on allocation (callers normally use an arena).
const AllocError = std.mem.Allocator.Error;

/// Substitution environment: `params[i]` is replaced by `args[i]`.
pub const Env = struct {
    alloc: std.mem.Allocator,
    params: []const []const u8,
    args: []const *ast.TypeRef,

    pub fn init(alloc: std.mem.Allocator, params: []const []const u8, args: []const *ast.TypeRef) Env {
        return .{ .alloc = alloc, .params = params, .args = args };
    }

    fn lookupParam(self: *const Env, name: []const u8) ?*const ast.TypeRef {
        for (self.params, 0..) |p, i| {
            if (std.mem.eql(u8, p, name)) {
                if (i >= self.args.len) return null; // defensive: malformed env
                return self.args[i];
            }
        }
        return null;
    }

    /// Substitute `t`, returning an arena-allocated clone.
    pub fn typeRef(self: *Env, t: *const ast.TypeRef) AllocError!*ast.TypeRef {
        // A bare generic parameter (`T`, no arguments) is replaced by a fresh
        // clone of the concrete type argument.
        if (t.* == .named and t.named.args.len == 0) {
            if (self.lookupParam(t.named.name)) |arg| return self.groundClone(arg);
        }
        const out = try self.alloc.create(ast.TypeRef);
        out.* = switch (t.*) {
            .named => |n| blk: {
                const args = try self.alloc.alloc(*ast.TypeRef, n.args.len);
                for (n.args, 0..) |a, i| args[i] = try self.typeRef(a);
                break :blk .{ .named = .{ .name = n.name, .args = args, .shared = n.shared } };
            },
            // RFC-0015: integer value arguments clone verbatim.
            .int_lit => |v| .{ .int_lit = v },
            // RFC-0015: `[N]T` — resolve to `[value]T` when N is a value param.
            .array_param => |x| blk: {
                const elem = try self.typeRef(x.elem);
                if (self.lookupParam(x.name)) |arg| {
                    if (arg.* == .int_lit) {
                        break :blk .{ .array = .{ .len = arg.int_lit, .elem = elem } };
                    }
                }
                break :blk .{ .array_param = .{ .name = x.name, .elem = elem } };
            },
            .slice => |c| .{ .slice = try self.typeRef(c) },
            .many_ptr => |c| .{ .many_ptr = try self.typeRef(c) },
            .array => |a| .{ .array = .{ .len = a.len, .elem = try self.typeRef(a.elem) } },
            .inferred_array => |c| .{ .inferred_array = try self.typeRef(c) },
            .optional => |c| .{ .optional = try self.typeRef(c) },
            .error_union => |c| .{ .error_union = try self.typeRef(c) },
            .error_set_union => |x| .{
                .error_set_union = .{ .set = x.set, .payload = try self.typeRef(x.payload) },
            },
            .ptr => |x| .{ .ptr = .{ .child = try self.typeRef(x.child), .mutable = x.mutable } },
            .raw_ptr => |x| .{ .raw_ptr = .{ .child = try self.typeRef(x.child), .mutable = x.mutable } },
            .func => |f| blk: {
                const params = try self.alloc.alloc(*ast.TypeRef, f.params.len);
                for (f.params, 0..) |pa, i| params[i] = try self.typeRef(pa);
                break :blk .{
                    .func = .{
                        .params = params,
                        .ret = if (f.ret) |r| try self.typeRef(r) else null,
                    },
                };
            },
        };
        return out;
    }

    /// Deep clone without substitution. Used for concrete type arguments (which
    /// are ground types produced by `TypeCtx.typeToRef`) so that different
    /// instantiations never share a `*ast.TypeRef`.
    fn groundClone(self: *Env, t: *const ast.TypeRef) AllocError!*ast.TypeRef {
        const out = try self.alloc.create(ast.TypeRef);
        out.* = switch (t.*) {
            .named => |n| blk: {
                const args = try self.alloc.alloc(*ast.TypeRef, n.args.len);
                for (n.args, 0..) |a, i| args[i] = try self.groundClone(a);
                break :blk .{ .named = .{ .name = n.name, .args = args, .shared = n.shared } };
            },
            .int_lit => |v| .{ .int_lit = v },
            .array_param => |x| .{ .array_param = .{ .name = x.name, .elem = try self.groundClone(x.elem) } },
            .slice => |c| .{ .slice = try self.groundClone(c) },
            .many_ptr => |c| .{ .many_ptr = try self.groundClone(c) },
            .array => |a| .{ .array = .{ .len = a.len, .elem = try self.groundClone(a.elem) } },
            .inferred_array => |c| .{ .inferred_array = try self.groundClone(c) },
            .optional => |c| .{ .optional = try self.groundClone(c) },
            .error_union => |c| .{ .error_union = try self.groundClone(c) },
            .error_set_union => |x| .{
                .error_set_union = .{ .set = x.set, .payload = try self.groundClone(x.payload) },
            },
            .ptr => |x| .{ .ptr = .{ .child = try self.groundClone(x.child), .mutable = x.mutable } },
            .raw_ptr => |x| .{ .raw_ptr = .{ .child = try self.groundClone(x.child), .mutable = x.mutable } },
            .func => |f| blk: {
                const params = try self.alloc.alloc(*ast.TypeRef, f.params.len);
                for (f.params, 0..) |pa, i| params[i] = try self.groundClone(pa);
                break :blk .{
                    .func = .{
                        .params = params,
                        .ret = if (f.ret) |r| try self.groundClone(r) else null,
                    },
                };
            },
        };
        return out;
    }

    /// Deep-clone `decl` with substitutions applied and renamed to `new_name`.
    ///
    /// `generics` is cleared because the clone is fully monomorphic. The input
    /// `decl` is not modified. Returns a fresh `*ast.FnDecl` from `self.alloc`.
    pub fn fnDecl(self: *Env, decl: *const ast.FnDecl, new_name: []const u8) AllocError!*ast.FnDecl {
        const params = try self.alloc.alloc(ast.Param, decl.params.len);
        for (decl.params, 0..) |p, i| {
            params[i] = .{
                .name = p.name,
                .ty = try self.typeRef(p.ty),
                .is_mut = p.is_mut,
                .is_self = p.is_self,
                .span = p.span,
            };
        }
        const attrs = try self.alloc.alloc([]const u8, decl.attrs.len);
        for (decl.attrs, 0..) |a, i| attrs[i] = a;
        const out = try self.alloc.create(ast.FnDecl);
        out.* = .{
            .name = new_name,
            .params = params,
            .ret = if (decl.ret) |r| try self.typeRef(r) else null,
            .body = if (decl.body) |b| try self.block(b) else null,
            .visibility = decl.visibility,
            .generics = &.{}, // monomorphized: no generic parameters remain
            .is_extern = decl.is_extern,
            .attrs = attrs,
            .span = decl.span,
        };
        return out;
    }

    /// Deep-clone a generic `struct`/`class` with type parameters substituted
    /// and renamed to `new_name` (RFC-0005). Method declarations are cloned via
    /// [`fnDecl`] with their **original names preserved** (the checker registers
    /// them under mangled keys such as `Box$i32.get`; `aggregate.methods` lookup
    /// keeps using the plain method name). `generics` is cleared; `kind`,
    /// `visibility` and `span` are preserved. The input AST is not modified.
    pub fn structDecl(self: *Env, decl: *const ast.StructDecl, new_name: []const u8) AllocError!*ast.StructDecl {
        const fields = try self.alloc.alloc(ast.FieldDecl, decl.fields.len);
        for (decl.fields, 0..) |f, i| {
            fields[i] = .{
                .name = f.name,
                .ty = try self.typeRef(f.ty),
                .visibility = f.visibility,
                .span = f.span,
            };
        }
        const methods = try self.alloc.alloc(*ast.FnDecl, decl.methods.len);
        for (decl.methods, 0..) |m, i| {
            // Method name stays as written; only the body/signature types change.
            methods[i] = try self.fnDecl(m, m.name);
        }
        const out = try self.alloc.create(ast.StructDecl);
        out.* = .{
            .kind = decl.kind,
            .name = new_name,
            .visibility = decl.visibility,
            .generics = &.{}, // monomorphized: no generic parameters remain
            .fields = fields,
            .methods = methods,
            .span = decl.span,
        };
        return out;
    }

    /// Deep-clone a generic enum with type parameters substituted and renamed
    /// to `new_name` (RFC-0005 / contract v1.6). Variant payload types are
    /// substituted (including composite forms such as `[]T` / `?T` / `Box<T>`);
    /// `generics` is cleared; `name`, `visibility` and `span` are preserved; the
    /// input AST is not modified.
    pub fn enumDecl(self: *Env, decl: *const ast.EnumDecl, new_name: []const u8) AllocError!*ast.EnumDecl {
        const variants = try self.alloc.alloc(ast.EnumVariant, decl.variants.len);
        for (decl.variants, 0..) |v, i| {
            variants[i] = .{
                .name = v.name,
                .payload = if (v.payload) |p| try self.typeRef(p) else null,
                .span = v.span,
            };
        }
        const out = try self.alloc.create(ast.EnumDecl);
        out.* = .{
            .name = new_name,
            .visibility = decl.visibility,
            .generics = &.{}, // monomorphized: no generic parameters remain
            .variants = variants,
            .span = decl.span,
        };
        return out;
    }

    // ---- expression / statement / block cloning ---------------------------

    fn typeRefList(self: *Env, items: []const *ast.TypeRef) AllocError![]const *ast.TypeRef {
        const out = try self.alloc.alloc(*ast.TypeRef, items.len);
        for (items, 0..) |t, i| out[i] = try self.typeRef(t);
        return out;
    }

    fn exprList(self: *Env, elems: []const *ast.Expr) AllocError![]const *ast.Expr {
        const out = try self.alloc.alloc(*ast.Expr, elems.len);
        for (elems, 0..) |e, i| out[i] = try self.expr(e);
        return out;
    }

    fn fieldInits(self: *Env, fields: []const ast.FieldInit) AllocError![]const ast.FieldInit {
        const out = try self.alloc.alloc(ast.FieldInit, fields.len);
        for (fields, 0..) |f, i| {
            out[i] = .{ .name = f.name, .value = try self.expr(f.value), .span = f.span };
        }
        return out;
    }

    fn expr(self: *Env, e: *const ast.Expr) AllocError!*ast.Expr {
        const out = try self.alloc.create(ast.Expr);
        out.* = switch (e.*) {
            .int_lit => |x| .{ .int_lit = x },
            .float_lit => |x| .{ .float_lit = x },
            .string_lit => |x| .{ .string_lit = x },
            .char_lit => |x| .{ .char_lit = x },
            .bool_lit => |x| .{ .bool_lit = x },
            .null_lit => |x| .{ .null_lit = x },
            .ident => |x| .{ .ident = x },
            .self_ref => |x| .{ .self_ref = x },
            .field => |x| .{ .field = .{ .obj = try self.expr(x.obj), .name = x.name, .span = x.span } },
            .index => |x| .{ .index = .{
                .obj = try self.expr(x.obj),
                .index = try self.expr(x.index),
                .span = x.span,
            } },
            .slice_expr => |x| .{ .slice_expr = .{
                .obj = try self.expr(x.obj),
                .start = if (x.start) |s| try self.expr(s) else null,
                .end = if (x.end) |en| try self.expr(en) else null,
                .span = x.span,
            } },
            .call => |x| .{
                .call = .{
                    .callee = try self.expr(x.callee),
                    .args = try self.exprList(x.args),
                    // Turbofish type arguments (RFC-0007) are cloned + substituted.
                    .type_args = try self.typeRefList(x.type_args),
                    .span = x.span,
                },
            },
            .unary => |x| .{ .unary = .{
                .op = x.op,
                .operand = try self.expr(x.operand),
                .span = x.span,
            } },
            .binary => |x| .{ .binary = .{
                .op = x.op,
                .lhs = try self.expr(x.lhs),
                .rhs = try self.expr(x.rhs),
                .span = x.span,
            } },
            .struct_init => |x| .{
                .struct_init = .{
                    .type_name = x.type_name,
                    // Explicit init type arguments `Box<i32> { ... }` (RFC-0007).
                    .type_args = try self.typeRefList(x.type_args),
                    .fields = try self.fieldInits(x.fields),
                    .span = x.span,
                },
            },
            .array_lit => |x| .{ .array_lit = .{
                .ty = if (x.ty) |ty| try self.typeRef(ty) else null,
                .elems = try self.exprList(x.elems),
                .span = x.span,
            } },
            .enum_lit => |x| .{ .enum_lit = .{
                .name = x.name,
                .payload = if (x.payload) |p| try self.expr(p) else null,
                .span = x.span,
            } },
            .cast => |x| .{ .cast = .{
                .operand = try self.expr(x.operand),
                .ty = try self.typeRef(x.ty),
                .span = x.span,
            } },
            .try_expr => |x| .{ .try_expr = .{ .operand = try self.expr(x.operand), .span = x.span } },
            .try_block => |x| .{ .try_block = .{
                .block = try self.block(x.block),
                .error_set = x.error_set,
                .span = x.span,
            } },
            .catch_expr => |x| .{ .catch_expr = .{
                .operand = try self.expr(x.operand),
                .binding = x.binding,
                .handler = try self.expr(x.handler),
                .span = x.span,
            } },
            .orelse_expr => |x| .{ .orelse_expr = .{
                .operand = try self.expr(x.operand),
                .fallback = try self.expr(x.fallback),
                .span = x.span,
            } },
            .unwrap => |x| .{ .unwrap = .{ .operand = try self.expr(x.operand), .span = x.span } },
            .builtin => |x| .{
                .builtin = .{
                    .name = x.name,
                    .args = try self.exprList(x.args),
                    // `@sizeOf(T)` type argument (RFC-0007).
                    .type_arg = if (x.type_arg) |t| try self.typeRef(t) else null,
                    .span = x.span,
                },
            },
            .if_expr => |x| .{ .if_expr = try self.ifExpr(x) },
            .match_expr => |x| .{ .match_expr = try self.matchExpr(x) },
            .block => |x| .{ .block = try self.block(x) },
            .unsafe_block => |x| .{ .unsafe_block = .{ .block = try self.block(x.block), .span = x.span } },
            .scope_block => |x| .{ .scope_block = .{ .body = try self.block(x.body), .span = x.span } },
            // RFC-0004 / M3-15: compile-time block expression; walk its body.
            .comptime_block => |x| .{ .comptime_block = .{ .block = try self.block(x.block), .span = x.span } },
        };
        return out;
    }

    fn ifExpr(self: *Env, x: *const ast.IfExpr) AllocError!*ast.IfExpr {
        const branches = try self.alloc.alloc(ast.IfExpr.Branch, x.branches.len);
        for (x.branches, 0..) |b, i| {
            branches[i] = .{
                .cond = try self.expr(b.cond),
                .capture = b.capture,
                .then = try self.block(b.then),
            };
        }
        const out = try self.alloc.create(ast.IfExpr);
        out.* = .{
            .branches = branches,
            .else_block = if (x.else_block) |b| try self.block(b) else null,
            .span = x.span,
        };
        return out;
    }

    fn matchExpr(self: *Env, x: *const ast.MatchExpr) AllocError!*ast.MatchExpr {
        const arms = try self.alloc.alloc(ast.MatchExpr.Arm, x.arms.len);
        for (x.arms, 0..) |a, i| {
            // `Pattern` contains no AST nodes; a value copy is a full clone.
            arms[i] = .{ .pattern = a.pattern, .body = try self.block(a.body) };
        }
        const out = try self.alloc.create(ast.MatchExpr);
        out.* = .{
            .subject = try self.expr(x.subject),
            .arms = arms,
            .span = x.span,
        };
        return out;
    }

    fn block(self: *Env, b: *const ast.Block) AllocError!*ast.Block {
        const stmts = try self.alloc.alloc(*ast.Stmt, b.stmts.len);
        for (b.stmts, 0..) |s, i| stmts[i] = try self.stmt(s);
        const out = try self.alloc.create(ast.Block);
        out.* = .{
            .stmts = stmts,
            .tail = if (b.tail) |t| try self.expr(t) else null,
            .span = b.span,
        };
        return out;
    }

    fn stmt(self: *Env, s: *const ast.Stmt) AllocError!*ast.Stmt {
        const out = try self.alloc.create(ast.Stmt);
        out.* = switch (s.*) {
            .let_decl => |x| .{ .let_decl = .{
                .name = x.name,
                .ty = if (x.ty) |t| try self.typeRef(t) else null,
                .init = if (x.init) |e| try self.expr(e) else null,
                .is_var = x.is_var,
                .span = x.span,
            } },
            .expr_stmt => |x| .{ .expr_stmt = .{ .expr = try self.expr(x.expr), .span = x.span } },
            .assign => |x| .{ .assign = .{
                .target = try self.expr(x.target),
                .op = x.op,
                .value = try self.expr(x.value),
                .span = x.span,
            } },
            .return_stmt => |x| .{ .return_stmt = .{
                .value = if (x.value) |e| try self.expr(e) else null,
                .span = x.span,
            } },
            .break_stmt => |x| .{ .break_stmt = x },
            .continue_stmt => |x| .{ .continue_stmt = x },
            .defer_stmt => |x| .{ .defer_stmt = .{ .body = try self.stmt(x.body), .span = x.span } },
            .while_stmt => |x| .{ .while_stmt = .{
                .cond = try self.expr(x.cond),
                .body = try self.block(x.body),
                .span = x.span,
            } },
            .for_stmt => |x| .{ .for_stmt = .{
                .binding = x.binding,
                .iter = try self.expr(x.iter),
                .body = try self.block(x.body),
                .span = x.span,
            } },
            .block_stmt => |x| .{ .block_stmt = .{ .block = try self.block(x.block), .span = x.span } },
            .spawn_stmt => |x| .{ .spawn_stmt = .{
                .callee = try self.expr(x.callee),
                .detach = x.detach,
                .span = x.span,
            } },
        };
        return out;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const diag = @import("diag.zig");
const parser = @import("parser.zig");

fn parseFirstFn(alloc: std.mem.Allocator, src: []const u8, bag: *diag.DiagBag) !*ast.FnDecl {
    const file = try parser.parseFile(alloc, src, bag);
    for (file.items) |item| {
        if (item == .fn_decl) return item.fn_decl;
    }
    return error.NoFunctionInSnippet;
}

fn parseFirstStruct(alloc: std.mem.Allocator, src: []const u8, bag: *diag.DiagBag) !*ast.StructDecl {
    const file = try parser.parseFile(alloc, src, bag);
    for (file.items) |item| {
        if (item == .struct_decl) return item.struct_decl;
    }
    return error.NoStructInSnippet;
}

fn parseFirstEnum(alloc: std.mem.Allocator, src: []const u8, bag: *diag.DiagBag) !*ast.EnumDecl {
    const file = try parser.parseFile(alloc, src, bag);
    for (file.items) |item| {
        if (item == .enum_decl) return item.enum_decl;
    }
    return error.NoEnumInSnippet;
}

fn namedType(alloc: std.mem.Allocator, name: []const u8) !*ast.TypeRef {
    const t = try alloc.create(ast.TypeRef);
    t.* = .{ .named = .{ .name = name } };
    return t;
}

fn intLit(alloc: std.mem.Allocator, value: u64) !*ast.TypeRef {
    const t = try alloc.create(ast.TypeRef);
    t.* = .{ .int_lit = value };
    return t;
}

fn namedName(t: *const ast.TypeRef) []const u8 {
    return t.named.name;
}

fn ptrDiff(a: anytype, b: @TypeOf(a)) bool {
    return @intFromPtr(a) != @intFromPtr(b);
}

fn findLet(block: *const ast.Block, name: []const u8) *ast.Stmt {
    for (block.stmts) |s| {
        if (s.* == .let_decl and std.mem.eql(u8, s.let_decl.name, name)) return s;
    }
    unreachable;
}

test "instantiate: typeRef substitutes a generic param with a fresh clone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);

    const t1 = try env.typeRef(f.params[0].ty);
    const t2 = try env.typeRef(f.params[0].ty);
    try testing.expect(t1.* == .named);
    try testing.expectEqualStrings("i32", namedName(t1));
    // Freshly allocated nodes: neither aliases the input nor the type argument.
    try testing.expect(ptrDiff(t1, f.params[0].ty));
    try testing.expect(ptrDiff(t1, i32_ref));
    try testing.expect(ptrDiff(t1, t2));
    // Input AST is untouched.
    try testing.expectEqualStrings("T", namedName(f.params[0].ty));

    // A name that is not a generic parameter is cloned verbatim.
    const widget = try env.typeRef(f.ret.?); // T -> i32 as well (sanity)
    try testing.expectEqualStrings("i32", namedName(widget));
}

test "instantiate: fnDecl deep-clones, renames, strips generics; input untouched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "id$i32");

    // Naming / generics.
    try testing.expectEqualStrings("id$i32", clone.name);
    try testing.expectEqualStrings("id", f.name);
    try testing.expectEqual(@as(usize, 0), clone.generics.len);
    try testing.expectEqual(@as(usize, 1), f.generics.len);

    // No node alias anywhere in the cloned tree.
    try testing.expect(ptrDiff(clone, f));
    try testing.expect(ptrDiff(clone.params.ptr, f.params.ptr));
    try testing.expect(ptrDiff(clone.params[0].ty, f.params[0].ty));
    try testing.expect(ptrDiff(clone.ret.?, f.ret.?));
    try testing.expect(ptrDiff(clone.body.?, f.body.?));
    try testing.expect(ptrDiff(clone.body.?.stmts.ptr, f.body.?.stmts.ptr));
    try testing.expect(ptrDiff(clone.body.?.stmts[0], f.body.?.stmts[0]));
    try testing.expect(ptrDiff(clone.body.?.stmts[0].return_stmt.value.?, f.body.?.stmts[0].return_stmt.value.?));

    // Substitution applied to params and return type.
    try testing.expectEqualStrings("i32", namedName(clone.params[0].ty));
    try testing.expectEqualStrings("i32", namedName(clone.ret.?));
    // ... while the input stays generic.
    try testing.expectEqualStrings("T", namedName(f.params[0].ty));
    try testing.expectEqualStrings("T", namedName(f.ret.?));
    try testing.expectEqualStrings("x", clone.params[0].name);
}

test "instantiate: two instantiations are independent; input unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    const str_ref = try namedType(alloc, "str");
    var p1 = [_][]const u8{"T"};
    var a1 = [_]*ast.TypeRef{i32_ref};
    var p2 = [_][]const u8{"T"};
    var a2 = [_]*ast.TypeRef{str_ref};
    var env_i32 = Env.init(alloc, &p1, &a1);
    var env_str = Env.init(alloc, &p2, &a2);

    const c_i32 = try env_i32.fnDecl(f, "id$i32");
    const c_str = try env_str.fnDecl(f, "id$str");

    try testing.expectEqualStrings("i32", namedName(c_i32.params[0].ty));
    try testing.expectEqualStrings("str", namedName(c_str.params[0].ty));
    try testing.expect(ptrDiff(c_i32.params[0].ty, c_str.params[0].ty));
    try testing.expect(ptrDiff(c_i32.body.?, c_str.body.?));
    try testing.expect(ptrDiff(c_i32.body.?.stmts[0], c_str.body.?.stmts[0]));
    try testing.expectEqualStrings("id$i32", c_i32.name);
    try testing.expectEqualStrings("id$str", c_str.name);

    // Creating the second clone did not modify the first or the original.
    try testing.expectEqualStrings("i32", namedName(c_i32.params[0].ty));
    try testing.expectEqualStrings("T", namedName(f.params[0].ty));
}

test "instantiate: nested type forms are substituted recursively" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn nested<T>(
        \\    a: []T,
        \\    b: ?T,
        \\    c: !T,
        \\    d: [3]T,
        \\    e: &T,
        \\    f: *mut T,
        \\    g: Pair<str, T>,
        \\    h: fn (T) -> T,
        \\    i: E!T,
        \\    j: Widget,
        \\) -> void {
        \\    return;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 10), f.params.len);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "nested$i32");
    const p = clone.params;

    try testing.expect(p[0].ty.* == .slice);
    try testing.expectEqualStrings("i32", namedName(p[0].ty.slice));
    try testing.expect(p[1].ty.* == .optional);
    try testing.expectEqualStrings("i32", namedName(p[1].ty.optional));
    try testing.expect(p[2].ty.* == .error_union);
    try testing.expectEqualStrings("i32", namedName(p[2].ty.error_union));
    try testing.expect(p[3].ty.* == .array and p[3].ty.array.len == 3);
    try testing.expectEqualStrings("i32", namedName(p[3].ty.array.elem));
    try testing.expect(p[4].ty.* == .ptr and !p[4].ty.ptr.mutable);
    try testing.expectEqualStrings("i32", namedName(p[4].ty.ptr.child));
    try testing.expect(p[5].ty.* == .raw_ptr and p[5].ty.raw_ptr.mutable);
    try testing.expectEqualStrings("i32", namedName(p[5].ty.raw_ptr.child));
    try testing.expect(p[6].ty.* == .named);
    try testing.expectEqualStrings("Pair", namedName(p[6].ty));
    try testing.expectEqual(@as(usize, 2), p[6].ty.named.args.len);
    try testing.expectEqualStrings("str", namedName(p[6].ty.named.args[0]));
    try testing.expectEqualStrings("i32", namedName(p[6].ty.named.args[1]));
    try testing.expect(p[7].ty.* == .func);
    try testing.expectEqualStrings("i32", namedName(p[7].ty.func.params[0]));
    try testing.expectEqualStrings("i32", namedName(p[7].ty.func.ret.?));
    try testing.expect(p[8].ty.* == .error_set_union);
    try testing.expectEqualStrings("E", p[8].ty.error_set_union.set);
    try testing.expectEqualStrings("i32", namedName(p[8].ty.error_set_union.payload));
    // Non-parameter names are preserved verbatim.
    try testing.expectEqualStrings("Widget", namedName(p[9].ty));

    // Composite nodes are fresh clones (no alias with the input).
    try testing.expect(ptrDiff(p[0].ty, f.params[0].ty));
    try testing.expect(ptrDiff(p[0].ty.slice, f.params[0].ty.slice));
    try testing.expect(ptrDiff(p[6].ty.named.args.ptr, f.params[6].ty.named.args.ptr));
    try testing.expect(ptrDiff(p[7].ty.func.params.ptr, f.params[7].ty.func.params.ptr));
    // Input AST still says T everywhere.
    try testing.expectEqualStrings("T", namedName(f.params[0].ty.slice));
    try testing.expectEqualStrings("T", namedName(f.params[8].ty.error_set_union.payload));
}

test "instantiate: body deep clone covers all statement/expression kinds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn rich<T>(x: T, n: i32, arr: []T) -> T {
        \\    var y = x;
        \\    let a = [2]T{x, x};
        \\    let p = Point { px: n, py: n };
        \\    let c = n as i64;
        \\    let r = maybe catch 0;
        \\    let o = maybe orelse x;
        \\    let u = x.?;
        \\    let b = @len(arr);
        \\    let v = arr[0];
        \\    let w = arr[0..1];
        \\    let fld = p.px;
        \\    let e = .add;
        \\    let s = "hi";
        \\    let ch = 'a';
        \\    let bt = true;
        \\    let z = null;
        \\    let fl = 1.5;
        \\    let tb = try { helper(x); };
        \\    if (n > 0) { y = x; } else { y = x; }
        \\    while (n > 0) { break; }
        \\    for item in arr { y = item; }
        \\    match n { 0 => { return x; } else => { return x; } }
        \\    defer cleanup();
        \\    unsafe { y = x; }
        \\    return y;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "rich$i32");
    const orig_body = f.body.?;
    const body = clone.body.?;
    try testing.expectEqual(orig_body.stmts.len, body.stmts.len);

    // Every statement node (and every nested block) is a fresh allocation.
    for (orig_body.stmts, body.stmts) |orig_s, new_s| {
        try testing.expect(ptrDiff(orig_s, new_s));
    }

    // array_lit: type `[2]T` substituted to `[2]i32`, elements cloned.
    const a_orig = findLet(orig_body, "a").let_decl.init.?;
    const a_new = findLet(body, "a").let_decl.init.?;
    try testing.expect(a_new.* == .array_lit and a_new.array_lit.ty != null);
    try testing.expectEqual(@as(u64, 2), a_new.array_lit.ty.?.array.len);
    try testing.expectEqualStrings("i32", namedName(a_new.array_lit.ty.?.array.elem));
    try testing.expectEqual(@as(usize, 2), a_new.array_lit.elems.len);
    try testing.expect(ptrDiff(a_new.array_lit.elems.ptr, a_orig.array_lit.elems.ptr));
    try testing.expect(ptrDiff(a_new.array_lit.elems[0], a_orig.array_lit.elems[0]));
    try testing.expectEqualStrings("T", namedName(a_orig.array_lit.ty.?.array.elem));

    // struct_init fields are cloned.
    const p_orig = findLet(orig_body, "p").let_decl.init.?;
    const p_new = findLet(body, "p").let_decl.init.?;
    try testing.expect(p_new.* == .struct_init);
    try testing.expectEqual(@as(usize, 2), p_new.struct_init.fields.len);
    try testing.expect(ptrDiff(p_new.struct_init.fields.ptr, p_orig.struct_init.fields.ptr));
    try testing.expect(ptrDiff(p_new.struct_init.fields[0].value, p_orig.struct_init.fields[0].value));

    // cast target type substituted/cloned.
    const c_new = findLet(body, "c").let_decl.init.?;
    try testing.expect(c_new.* == .cast);
    try testing.expectEqualStrings("i64", namedName(c_new.cast.ty));
    // catch / orelse / unwrap / builtin / index / slice / field / enum_lit kept.
    try testing.expect(findLet(body, "r").let_decl.init.?.* == .catch_expr);
    try testing.expect(findLet(body, "o").let_decl.init.?.* == .orelse_expr);
    try testing.expect(findLet(body, "u").let_decl.init.?.* == .unwrap);
    try testing.expect(findLet(body, "b").let_decl.init.?.* == .builtin);
    try testing.expect(findLet(body, "v").let_decl.init.?.* == .index);
    try testing.expect(findLet(body, "w").let_decl.init.?.* == .slice_expr);
    try testing.expect(findLet(body, "fld").let_decl.init.?.* == .field);
    try testing.expect(findLet(body, "e").let_decl.init.?.* == .enum_lit);
    try testing.expect(findLet(body, "tb").let_decl.init.?.* == .try_block);

    // Control-flow statements: blocks/branches/arms are fresh clones too.
    var saw_if = false;
    var saw_match = false;
    var saw_unsafe = false;
    for (body.stmts, orig_body.stmts) |new_s, orig_s| {
        if (new_s.* == .expr_stmt) {
            switch (new_s.expr_stmt.expr.*) {
                .if_expr => |x| {
                    saw_if = true;
                    try testing.expect(ptrDiff(x, orig_s.expr_stmt.expr.if_expr));
                    try testing.expectEqual(@as(usize, 1), x.branches.len);
                    try testing.expect(ptrDiff(x.branches.ptr, orig_s.expr_stmt.expr.if_expr.branches.ptr));
                    try testing.expect(ptrDiff(x.branches[0].cond, orig_s.expr_stmt.expr.if_expr.branches[0].cond));
                    try testing.expect(ptrDiff(x.branches[0].then, orig_s.expr_stmt.expr.if_expr.branches[0].then));
                    try testing.expect(x.else_block != null);
                },
                .match_expr => |x| {
                    saw_match = true;
                    try testing.expectEqual(@as(usize, 2), x.arms.len);
                    try testing.expect(ptrDiff(x.arms.ptr, orig_s.expr_stmt.expr.match_expr.arms.ptr));
                    try testing.expect(ptrDiff(x.arms[0].body, orig_s.expr_stmt.expr.match_expr.arms[0].body));
                },
                .unsafe_block => |x| {
                    saw_unsafe = true;
                    try testing.expect(ptrDiff(x.block, orig_s.expr_stmt.expr.unsafe_block.block));
                },
                else => {},
            }
        }
    }
    try testing.expect(saw_if and saw_match and saw_unsafe);
}

test "instantiate: call expressions inside the body are cloned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn caller<T>(x: T, n: i32) -> T {
        \\    let z = helper(x, n);
        \\    let w = other(z, x);
        \\    return z;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "caller$i32");
    const orig_z = findLet(f.body.?, "z").let_decl.init.?;
    const new_z = findLet(clone.body.?, "z").let_decl.init.?;
    try testing.expect(new_z.* == .call and orig_z.* == .call);
    try testing.expect(ptrDiff(new_z.call.callee, orig_z.call.callee));
    try testing.expectEqual(@as(usize, 2), new_z.call.args.len);
    try testing.expect(ptrDiff(new_z.call.args.ptr, orig_z.call.args.ptr));
    for (new_z.call.args, orig_z.call.args) |new_arg, orig_arg| {
        try testing.expect(ptrDiff(new_arg, orig_arg));
    }
    // A nested call (inside expression position) is cloned as well.
    const orig_w = findLet(f.body.?, "w").let_decl.init.?;
    const new_w = findLet(clone.body.?, "w").let_decl.init.?;
    try testing.expect(new_w.* == .call);
    try testing.expect(ptrDiff(new_w.call.args[0], orig_w.call.args[0]));
}

test "instantiate: attrs/visibility/is_extern/span preserved; extern has no body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\#[test]
        \\pub extern fn raw<T>(p: T) -> T;
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expect(f.is_extern and f.body == null);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "raw$i32");
    try testing.expect(clone.is_extern);
    try testing.expect(clone.body == null);
    try testing.expectEqual(ast.Visibility.public, clone.visibility);
    try testing.expect(clone.isTest());
    try testing.expectEqual(@as(usize, 1), clone.attrs.len);
    try testing.expectEqualStrings("test", clone.attrs[0]);
    try testing.expectEqual(f.span.line, clone.span.line);
    try testing.expectEqualStrings("i32", namedName(clone.params[0].ty));
    try testing.expectEqualStrings("i32", namedName(clone.ret.?));
}

test "instantiate: multiple generic params + unmatched names preserved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn pair<A, B>(a: A, b: B) -> Map<A, B> {
        \\    return undefined;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    const str_ref = try namedType(alloc, "str");
    var params = [_][]const u8{ "A", "B" };
    var args = [_]*ast.TypeRef{ i32_ref, str_ref };
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "pair$i32$str");
    try testing.expectEqualStrings("i32", namedName(clone.params[0].ty));
    try testing.expectEqualStrings("str", namedName(clone.params[1].ty));
    const ret = clone.ret.?;
    try testing.expect(ret.* == .named and std.mem.eql(u8, ret.named.name, "Map"));
    try testing.expectEqual(@as(usize, 2), ret.named.args.len);
    try testing.expectEqualStrings("i32", namedName(ret.named.args[0]));
    try testing.expectEqualStrings("str", namedName(ret.named.args[1]));
}

// ---------------------------------------------------------------------------
// M2-3 generic aggregates (RFC-0005)
// ---------------------------------------------------------------------------

const box_source =
    \\struct Box<T> {
    \\    value: T
    \\
    \\    fn get(self: &Box<T>) -> T {
    \\        return self.value;
    \\    }
    \\
    \\    fn set(self: &mut Box<T>, v: T) -> void {
    \\        self.value = v;
    \\    }
    \\}
;

test "instantiate: structDecl substitutes fields + method signature/body (T=i32)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const decl = try parseFirstStruct(alloc, box_source, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 1), decl.generics.len);
    try testing.expectEqual(@as(usize, 2), decl.methods.len);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.structDecl(decl, "Box$i32");

    // Declaration identity / shape.
    try testing.expectEqualStrings("Box$i32", clone.name);
    try testing.expectEqual(ast.AggregateKind.struct_, clone.kind);
    try testing.expectEqual(@as(usize, 0), clone.generics.len);
    try testing.expect(ptrDiff(clone, decl));
    try testing.expect(ptrDiff(clone.fields.ptr, decl.fields.ptr));
    try testing.expect(ptrDiff(clone.methods.ptr, decl.methods.ptr));

    // Field type substituted, fresh node.
    try testing.expectEqual(@as(usize, 1), clone.fields.len);
    try testing.expectEqualStrings("i32", namedName(clone.fields[0].ty));
    try testing.expect(ptrDiff(clone.fields[0].ty, decl.fields[0].ty));

    // Methods are cloned via fnDecl: names preserved, bodies deep-copied,
    // `self: &Box<T>` and the return `T` substituted.
    const get = clone.methods[0];
    try testing.expectEqualStrings("get", get.name);
    try testing.expectEqual(@as(usize, 0), get.generics.len);
    try testing.expect(get.params[0].is_self);
    try testing.expect(get.params[0].ty.* == .ptr);
    const self_box = get.params[0].ty.ptr.child;
    try testing.expect(self_box.* == .named);
    try testing.expectEqualStrings("Box", namedName(self_box));
    try testing.expectEqual(@as(usize, 1), self_box.named.args.len);
    try testing.expectEqualStrings("i32", namedName(self_box.named.args[0]));
    try testing.expectEqualStrings("i32", namedName(get.ret.?));
    try testing.expect(ptrDiff(get, decl.methods[0]));
    try testing.expect(ptrDiff(get.body.?, decl.methods[0].body.?));
    try testing.expect(ptrDiff(get.body.?.stmts[0], decl.methods[0].body.?.stmts[0]));
    const ret_val = get.body.?.stmts[0].return_stmt.value.?;
    try testing.expect(ret_val.* == .field);
    try testing.expect(ptrDiff(ret_val, decl.methods[0].body.?.stmts[0].return_stmt.value.?));

    const set = clone.methods[1];
    try testing.expectEqualStrings("set", set.name);
    try testing.expectEqual(@as(usize, 2), set.params.len);
    try testing.expectEqualStrings("i32", namedName(set.params[1].ty)); // v: T
    try testing.expect(set.params[0].ty.ptr.mutable);
    const assign = set.body.?.stmts[0];
    try testing.expect(assign.* == .assign);
    try testing.expect(ptrDiff(assign, decl.methods[1].body.?.stmts[0]));

    // Input AST untouched.
    try testing.expectEqual(ast.AggregateKind.struct_, decl.kind);
    try testing.expectEqual(@as(usize, 1), decl.generics.len);
    try testing.expectEqualStrings("T", namedName(decl.fields[0].ty));
    try testing.expectEqualStrings("T", namedName(decl.methods[0].ret.?));
    try testing.expectEqualStrings("T", namedName(decl.methods[1].params[1].ty));
    try testing.expectEqualStrings("T", namedName(decl.methods[0].params[0].ty.ptr.child.named.args[0]));
}

test "instantiate: Box<T> T=str clone is independent from T=i32 clone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const decl = try parseFirstStruct(alloc, box_source, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    const str_ref = try namedType(alloc, "str");
    var p1 = [_][]const u8{"T"};
    var a1 = [_]*ast.TypeRef{i32_ref};
    var p2 = [_][]const u8{"T"};
    var a2 = [_]*ast.TypeRef{str_ref};
    var env_i32 = Env.init(alloc, &p1, &a1);
    var env_str = Env.init(alloc, &p2, &a2);
    const b_i32 = try env_i32.structDecl(decl, "Box$i32");
    const b_str = try env_str.structDecl(decl, "Box$str");

    try testing.expectEqualStrings("i32", namedName(b_i32.fields[0].ty));
    try testing.expectEqualStrings("str", namedName(b_str.fields[0].ty));
    try testing.expectEqualStrings("i32", namedName(b_i32.methods[0].ret.?));
    try testing.expectEqualStrings("str", namedName(b_str.methods[0].ret.?));
    try testing.expectEqualStrings("str", namedName(b_str.methods[1].params[1].ty));
    try testing.expect(ptrDiff(b_i32.fields[0].ty, b_str.fields[0].ty));
    try testing.expect(ptrDiff(b_i32.methods[0], b_str.methods[0]));
    try testing.expect(ptrDiff(b_i32.methods[0].body.?, b_str.methods[0].body.?));
    // Neither clone leaks into the other or into the input.
    try testing.expectEqualStrings("i32", namedName(b_i32.fields[0].ty));
    try testing.expectEqualStrings("T", namedName(decl.fields[0].ty));
}

test "instantiate: Pair<A, B> class clone (kind/visibility/self/return/struct init)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const decl = try parseFirstStruct(alloc,
        \\pub class Pair<A, B> {
        \\    first: A
        \\    second: B
        \\
        \\    fn swap(self: &mut Pair<A, B>) -> Pair<A, B> {
        \\        return Pair { first: self.second, second: self.first };
        \\    }
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(ast.AggregateKind.class, decl.kind);

    const i32_ref = try namedType(alloc, "i32");
    const str_ref = try namedType(alloc, "str");
    var params = [_][]const u8{ "A", "B" };
    var args = [_]*ast.TypeRef{ i32_ref, str_ref };
    var env = Env.init(alloc, &params, &args);
    const clone = try env.structDecl(decl, "Pair$i32$str");

    try testing.expectEqual(ast.AggregateKind.class, clone.kind); // kind preserved
    try testing.expectEqual(ast.Visibility.public, clone.visibility); // visibility preserved
    try testing.expectEqual(@as(usize, 0), clone.generics.len);
    try testing.expectEqualStrings("Pair$i32$str", clone.name);
    try testing.expectEqualStrings("i32", namedName(clone.fields[0].ty));
    try testing.expectEqualStrings("str", namedName(clone.fields[1].ty));

    const swap = clone.methods[0];
    const self_pair = swap.params[0].ty.ptr.child;
    try testing.expectEqualStrings("Pair", namedName(self_pair));
    try testing.expectEqual(@as(usize, 2), self_pair.named.args.len);
    try testing.expectEqualStrings("i32", namedName(self_pair.named.args[0]));
    try testing.expectEqualStrings("str", namedName(self_pair.named.args[1]));
    const ret = swap.ret.?;
    try testing.expectEqualStrings("Pair", namedName(ret));
    try testing.expectEqualStrings("i32", namedName(ret.named.args[0]));
    try testing.expectEqualStrings("str", namedName(ret.named.args[1]));

    // Method body struct literal / field accesses are deep-cloned.
    const ret_expr = swap.body.?.stmts[0].return_stmt.value.?;
    try testing.expect(ret_expr.* == .struct_init);
    try testing.expectEqual(@as(usize, 2), ret_expr.struct_init.fields.len);
    const orig_ret_expr = decl.methods[0].body.?.stmts[0].return_stmt.value.?;
    try testing.expect(ptrDiff(ret_expr.struct_init.fields.ptr, orig_ret_expr.struct_init.fields.ptr));
    try testing.expect(ptrDiff(ret_expr.struct_init.fields[0].value, orig_ret_expr.struct_init.fields[0].value));

    // Input untouched.
    try testing.expectEqualStrings("A", namedName(decl.fields[0].ty));
    try testing.expectEqualStrings("B", namedName(decl.methods[0].ret.?.named.args[1]));
}

test "instantiate: nested Box<Box<i32>> substitution" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const decl = try parseFirstStruct(alloc, box_source, &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    // Type argument: Box<i32>
    const inner_i32 = try namedType(alloc, "i32");
    const box_i32 = try alloc.create(ast.TypeRef);
    const inner_args = try alloc.alloc(*ast.TypeRef, 1);
    inner_args[0] = inner_i32;
    box_i32.* = .{ .named = .{ .name = "Box", .args = inner_args } };

    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{box_i32};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.structDecl(decl, "Box$Box$i32");

    // Instantiating `Box<T>` with `T = Box<i32>` gives the instance `Box$Box$i32`
    // whose field type is `Box<i32>` (a reference to the nested instantiation).
    const field_ty = clone.fields[0].ty;
    try testing.expectEqualStrings("Box", namedName(field_ty));
    try testing.expectEqual(@as(usize, 1), field_ty.named.args.len);
    try testing.expectEqualStrings("i32", namedName(field_ty.named.args[0]));

    // The nested type is a fresh deep clone (no alias with the type argument),
    // including the nested argument node itself.
    try testing.expect(ptrDiff(field_ty, box_i32));
    try testing.expect(ptrDiff(field_ty.named.args.ptr, box_i32.named.args.ptr));
    try testing.expect(ptrDiff(field_ty.named.args[0], inner_i32));
    try testing.expect(ptrDiff(field_ty.named.args[0], box_i32.named.args[0]));

    // Method return type is `T` -> `Box<i32>` as well.
    const ret = clone.methods[0].ret.?;
    try testing.expectEqualStrings("Box", namedName(ret));
    try testing.expectEqualStrings("i32", namedName(ret.named.args[0]));

    // Input untouched.
    try testing.expectEqualStrings("T", namedName(decl.fields[0].ty));
}

test "instantiate: enumDecl substitutes variant payload types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const decl = try parseFirstEnum(alloc,
        \\pub enum Maybe<T> {
        \\    none,
        \\    some(T),
        \\    many([]T),
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 3), decl.variants.len);
    try testing.expectEqual(@as(usize, 1), decl.generics.len);
    try testing.expectEqualStrings("T", decl.generics[0].name);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.enumDecl(decl, "Maybe$i32");

    try testing.expectEqualStrings("Maybe$i32", clone.name);
    try testing.expectEqual(ast.Visibility.public, clone.visibility); // preserved
    try testing.expectEqual(@as(usize, 0), clone.generics.len); // cleared
    try testing.expect(ptrDiff(clone, decl));
    try testing.expect(ptrDiff(clone.variants.ptr, decl.variants.ptr));
    try testing.expectEqual(@as(usize, 3), clone.variants.len);
    try testing.expect(clone.variants[0].payload == null); // none
    try testing.expectEqualStrings("some", clone.variants[1].name);
    try testing.expectEqualStrings("i32", namedName(clone.variants[1].payload.?));
    try testing.expect(clone.variants[2].payload.?.* == .slice);
    try testing.expectEqualStrings("i32", namedName(clone.variants[2].payload.?.slice));
    try testing.expect(ptrDiff(clone.variants[1].payload.?, decl.variants[1].payload.?));
    try testing.expect(ptrDiff(clone.variants[2].payload.?.slice, decl.variants[2].payload.?.slice));

    // Input untouched.
    try testing.expectEqualStrings("T", namedName(decl.variants[1].payload.?));
    try testing.expectEqualStrings("T", namedName(decl.variants[2].payload.?.slice));
}

test "instantiate: RFC-0007 call/struct-init/builtin type args are cloned & substituted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn f<T>(x: T) -> void {
        \\    let a = make<T>();
        \\    let b = Box<T> { value: x };
        \\    let c = @sizeOf(T);
        \\    let d = @sizeOf(i32);
        \\    let e = make<Pair<T, i32>>(x);
        \\    return;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "f$i32");
    const orig_body = f.body.?;
    const body = clone.body.?;

    // Turbofish call: type_args cloned + T substituted.
    const orig_a = findLet(orig_body, "a").let_decl.init.?;
    const new_a = findLet(body, "a").let_decl.init.?;
    try testing.expect(new_a.* == .call and orig_a.* == .call);
    try testing.expectEqual(@as(usize, 1), new_a.call.type_args.len);
    try testing.expectEqualStrings("i32", namedName(new_a.call.type_args[0]));
    try testing.expect(ptrDiff(new_a.call.type_args.ptr, orig_a.call.type_args.ptr));
    try testing.expect(ptrDiff(new_a.call.type_args[0], orig_a.call.type_args[0]));
    try testing.expectEqualStrings("T", namedName(orig_a.call.type_args[0]));

    // Explicit struct init: type_args cloned + T substituted, fields cloned.
    const orig_b = findLet(orig_body, "b").let_decl.init.?;
    const new_b = findLet(body, "b").let_decl.init.?;
    try testing.expect(new_b.* == .struct_init);
    try testing.expectEqual(@as(usize, 1), new_b.struct_init.type_args.len);
    try testing.expectEqualStrings("i32", namedName(new_b.struct_init.type_args[0]));
    try testing.expect(ptrDiff(new_b.struct_init.type_args[0], orig_b.struct_init.type_args[0]));
    try testing.expect(ptrDiff(new_b.struct_init.fields[0].value, orig_b.struct_init.fields[0].value));

    // @sizeOf(T) -> @sizeOf(i32); @sizeOf(i32) stays i32 (fresh clone).
    const orig_c = findLet(orig_body, "c").let_decl.init.?;
    const new_c = findLet(body, "c").let_decl.init.?;
    try testing.expect(new_c.* == .builtin);
    try testing.expectEqualStrings("i32", namedName(new_c.builtin.type_arg.?));
    try testing.expect(ptrDiff(new_c.builtin.type_arg.?, orig_c.builtin.type_arg.?));
    try testing.expectEqualStrings("T", namedName(orig_c.builtin.type_arg.?));
    const new_d = findLet(body, "d").let_decl.init.?;
    try testing.expect(new_d.* == .builtin);
    try testing.expectEqualStrings("i32", namedName(new_d.builtin.type_arg.?));

    // Nested type args inside a turbofish: Pair<T, i32> -> Pair<i32, i32>.
    const new_e = findLet(body, "e").let_decl.init.?;
    try testing.expect(new_e.* == .call);
    const pair_arg = new_e.call.type_args[0];
    try testing.expectEqualStrings("Pair", namedName(pair_arg));
    try testing.expectEqual(@as(usize, 2), pair_arg.named.args.len);
    try testing.expectEqualStrings("i32", namedName(pair_arg.named.args[0]));
    try testing.expectEqualStrings("i32", namedName(pair_arg.named.args[1]));

    // Input AST untouched.
    try testing.expectEqualStrings("T", namedName(orig_a.call.type_args[0]));
    try testing.expectEqualStrings("T", namedName(orig_b.struct_init.type_args[0]));
    try testing.expectEqualStrings("T", namedName(orig_c.builtin.type_arg.?));
}

test "instantiate: RFC-0009 scope_block and spawn_stmt are deep-cloned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn f<T>(x: T) -> void {
        \\    scope {
        \\        spawn work<T>(x);
        \\        detach cleanup();
        \\    }
        \\    let s = scope { helper(); };
        \\    return;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "f$i32");
    const orig_body = f.body.?;
    const body = clone.body.?;

    // Scope block (as a statement expression) is freshly cloned.
    const orig_scope = orig_body.stmts[0].expr_stmt.expr.scope_block;
    const new_scope = body.stmts[0].expr_stmt.expr.scope_block;
    try testing.expect(ptrDiff(new_scope.body, orig_scope.body));
    try testing.expect(ptrDiff(new_scope.body.stmts.ptr, orig_scope.body.stmts.ptr));
    try testing.expectEqual(@as(usize, 2), new_scope.body.stmts.len);

    // spawn work<T>(x); -> callee call cloned and its type_args substituted.
    const orig_spawn = orig_scope.body.stmts[0].spawn_stmt;
    const new_spawn = new_scope.body.stmts[0].spawn_stmt;
    try testing.expect(!new_spawn.detach);
    try testing.expect(ptrDiff(new_spawn.callee, orig_spawn.callee));
    try testing.expect(new_spawn.callee.* == .call and orig_spawn.callee.* == .call);
    try testing.expectEqual(@as(usize, 1), new_spawn.callee.call.type_args.len);
    try testing.expectEqualStrings("i32", namedName(new_spawn.callee.call.type_args[0]));
    try testing.expect(ptrDiff(new_spawn.callee.call.type_args[0], orig_spawn.callee.call.type_args[0]));
    try testing.expect(ptrDiff(new_spawn.callee.call.args[0], orig_spawn.callee.call.args[0]));

    // detach cleanup(); -> detach flag preserved, callee cloned.
    const orig_detach = orig_scope.body.stmts[1].spawn_stmt;
    const new_detach = new_scope.body.stmts[1].spawn_stmt;
    try testing.expect(new_detach.detach);
    try testing.expect(ptrDiff(new_detach.callee, orig_detach.callee));

    // Scope block in expression position (let initializer) cloned too.
    const orig_let = findLet(orig_body, "s").let_decl.init.?;
    const new_let = findLet(body, "s").let_decl.init.?;
    try testing.expect(new_let.* == .scope_block);
    try testing.expect(ptrDiff(new_let.scope_block.body, orig_let.scope_block.body));

    // Input AST untouched.
    try testing.expectEqualStrings("T", namedName(orig_spawn.callee.call.type_args[0]));
    try testing.expect(!orig_spawn.detach);
}

// ---------------------------------------------------------------------------
// M2-19 comptime value parameters (RFC-0015)
// ---------------------------------------------------------------------------

test "instantiate: Buf<T, comptime N: usize> struct with [N]T resolved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const decl = try parseFirstStruct(alloc,
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\    len: usize
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), decl.generics.len);
    try testing.expect(decl.generics[1].is_comptime);
    try testing.expect(decl.fields[0].ty.* == .array_param);

    const i32_ref = try namedType(alloc, "i32");
    const n4 = try intLit(alloc, 4);
    const n8 = try intLit(alloc, 8);
    var p4 = [_][]const u8{ "T", "N" };
    var a4 = [_]*ast.TypeRef{ i32_ref, n4 };
    var p8 = [_][]const u8{ "T", "N" };
    var a8 = [_]*ast.TypeRef{ i32_ref, n8 };
    var env4 = Env.init(alloc, &p4, &a4);
    var env8 = Env.init(alloc, &p8, &a8);

    const buf4 = try env4.structDecl(decl, "Buf$i32$4");
    const buf8 = try env8.structDecl(decl, "Buf$i32$8");
    try testing.expectEqual(@as(usize, 0), buf4.generics.len);

    // `[N]T` -> `[4]i32` / `[8]i32`.
    try testing.expect(buf4.fields[0].ty.* == .array);
    try testing.expectEqual(@as(u64, 4), buf4.fields[0].ty.array.len);
    try testing.expectEqualStrings("i32", namedName(buf4.fields[0].ty.array.elem));
    try testing.expect(buf8.fields[0].ty.* == .array);
    try testing.expectEqual(@as(u64, 8), buf8.fields[0].ty.array.len);
    try testing.expect(ptrDiff(buf4.fields[0].ty, buf8.fields[0].ty));
    // `len: usize` is untouched.
    try testing.expectEqualStrings("usize", namedName(buf4.fields[1].ty));

    // Input AST not modified: still `[N]T`.
    try testing.expect(decl.fields[0].ty.* == .array_param);
    try testing.expectEqualStrings("N", decl.fields[0].ty.array_param.name);
    try testing.expectEqualStrings("T", decl.fields[0].ty.array_param.elem.named.name);
}

test "instantiate: generic fn with mixed type + comptime value params" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn first<T, comptime N: usize>(b: Buf<T, N>) -> [N]T {
        \\    let out: [N]T = b.data;
        \\    return out;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);
    try testing.expectEqual(@as(usize, 2), f.generics.len);

    const i32_ref = try namedType(alloc, "i32");
    const n4 = try intLit(alloc, 4);
    const n8 = try intLit(alloc, 8);
    var p4 = [_][]const u8{ "T", "N" };
    var a4 = [_]*ast.TypeRef{ i32_ref, n4 };
    var p8 = [_][]const u8{ "T", "N" };
    var a8 = [_]*ast.TypeRef{ i32_ref, n8 };
    var env4 = Env.init(alloc, &p4, &a4);
    var env8 = Env.init(alloc, &p8, &a8);

    const c4 = try env4.fnDecl(f, "first$i32$4");
    const c8 = try env8.fnDecl(f, "first$i32$8");

    // Parameter `Buf<T, N>` -> `Buf<i32, 4>`: mixed type/value named args.
    const p_ty = c4.params[0].ty;
    try testing.expect(p_ty.* == .named);
    try testing.expectEqualStrings("Buf", p_ty.named.name);
    try testing.expectEqual(@as(usize, 2), p_ty.named.args.len);
    try testing.expectEqualStrings("i32", namedName(p_ty.named.args[0]));
    try testing.expect(p_ty.named.args[1].* == .int_lit);
    try testing.expectEqual(@as(u64, 4), p_ty.named.args[1].int_lit);
    // The value argument node is a fresh clone (no alias with the env arg).
    try testing.expect(ptrDiff(p_ty.named.args[1], n4));

    // Return `[N]T` -> `[4]i32` (and `[8]i32` for the other instance).
    const ret4 = c4.ret.?;
    try testing.expect(ret4.* == .array and ret4.array.len == 4);
    try testing.expectEqualStrings("i32", namedName(ret4.array.elem));
    const ret8 = c8.ret.?;
    try testing.expect(ret8.* == .array and ret8.array.len == 8);
    try testing.expect(ptrDiff(ret4, ret8));

    // Local `let out: [N]T` inside the body is substituted too.
    const out4 = findLet(c4.body.?, "out").let_decl.ty.?;
    try testing.expect(out4.* == .array and out4.array.len == 4);
    const out8 = findLet(c8.body.?, "out").let_decl.ty.?;
    try testing.expect(out8.* == .array and out8.array.len == 8);

    // Input AST untouched.
    try testing.expect(f.params[0].ty.named.args[1].named.name[0] == 'N');
    try testing.expect(f.ret.?.* == .array_param);
    try testing.expectEqualStrings("N", f.ret.?.array_param.name);
    const orig_out = findLet(f.body.?, "out").let_decl.ty.?;
    try testing.expect(orig_out.* == .array_param);
}

test "instantiate: array literal with comptime length parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn f<T, comptime N: usize>(x: T) -> void {
        \\    let a = [N]T{x, x, x, x};
        \\    return;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    const n4 = try intLit(alloc, 4);
    var params = [_][]const u8{ "T", "N" };
    var args = [_]*ast.TypeRef{ i32_ref, n4 };
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "f$i32$4");
    const new_a = findLet(clone.body.?, "a").let_decl.init.?;
    try testing.expect(new_a.* == .array_lit);
    const ty = new_a.array_lit.ty.?;
    try testing.expect(ty.* == .array);
    try testing.expectEqual(@as(u64, 4), ty.array.len);
    try testing.expectEqualStrings("i32", namedName(ty.array.elem));
    try testing.expectEqual(@as(usize, 4), new_a.array_lit.elems.len);
    // Input AST kept `[N]T`.
    const orig_a = findLet(f.body.?, "a").let_decl.init.?;
    try testing.expect(orig_a.array_lit.ty.?.* == .array_param);
    try testing.expectEqualStrings("N", orig_a.array_lit.ty.?.array_param.name);
}

test "instantiate: RFC-0019 dyn generic arguments are substituted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    // Generic interface/impl declarations are not monomorphized here, but the
    // `dyn Container<T>` type form carries args in `named.args`, so ordinary
    // type substitution covers it.
    const f = try parseFirstFn(alloc,
        \\fn f<T>(x: dyn Container<T>, y: Box<T>) -> void {
        \\    return;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "f$i32");

    const dyn_ty = clone.params[0].ty;
    try testing.expect(dyn_ty.* == .named);
    try testing.expectEqualStrings("dyn Container", dyn_ty.named.name);
    try testing.expectEqual(@as(usize, 1), dyn_ty.named.args.len);
    try testing.expectEqualStrings("i32", namedName(dyn_ty.named.args[0]));
    try testing.expect(ptrDiff(dyn_ty.named.args[0], f.params[0].ty.named.args[0]));

    // Sibling `Box<T>` param substituted as usual.
    try testing.expectEqualStrings("Box", namedName(clone.params[1].ty));
    try testing.expectEqualStrings("i32", namedName(clone.params[1].ty.named.args[0]));

    // Input AST untouched.
    try testing.expectEqualStrings("dyn Container", f.params[0].ty.named.name);
    try testing.expectEqualStrings("T", namedName(f.params[0].ty.named.args[0]));
}

test "instantiate: RFC-0004 comptime blocks are cloned with substitutions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bag = diag.DiagBag.init(alloc);
    const f = try parseFirstFn(alloc,
        \\fn f<T>(x: T) -> void {
        \\    let y = comptime { 1 as T };
        \\    let z = comptime {
        \\        if (true) {
        \\            comptime { 2 as T }
        \\        } else {
        \\            0
        \\        }
        \\    };
        \\    return;
        \\}
    , &bag);
    try testing.expectEqual(@as(usize, 0), bag.error_count);

    const i32_ref = try namedType(alloc, "i32");
    var params = [_][]const u8{"T"};
    var args = [_]*ast.TypeRef{i32_ref};
    var env = Env.init(alloc, &params, &args);
    const clone = try env.fnDecl(f, "f$i32");
    const orig_body = f.body.?;
    const body = clone.body.?;

    // `comptime { 1 as T }` -> `comptime { 1 as i32 }`, body deep-cloned.
    const orig_y = findLet(orig_body, "y").let_decl.init.?;
    const new_y = findLet(body, "y").let_decl.init.?;
    try testing.expect(new_y.* == .comptime_block);
    try testing.expect(ptrDiff(new_y.comptime_block.block, orig_y.comptime_block.block));
    const y_cast = new_y.comptime_block.block.tail.?;
    try testing.expect(y_cast.* == .cast);
    try testing.expectEqualStrings("i32", namedName(y_cast.cast.ty));
    try testing.expect(ptrDiff(y_cast.cast.ty, orig_y.comptime_block.block.tail.?.cast.ty));

    // Nested comptime block inside an if inside a comptime block is walked too.
    const new_z = findLet(body, "z").let_decl.init.?;
    try testing.expect(new_z.* == .comptime_block);
    const z_if = new_z.comptime_block.block.tail.?;
    try testing.expect(z_if.* == .if_expr);
    const then_block = z_if.if_expr.branches[0].then;
    try testing.expect(then_block.tail != null and then_block.tail.?.* == .comptime_block);
    const inner_cast = then_block.tail.?.comptime_block.block.tail.?;
    try testing.expect(inner_cast.* == .cast);
    try testing.expectEqualStrings("i32", namedName(inner_cast.cast.ty));

    // Input AST untouched.
    try testing.expectEqualStrings("T", namedName(orig_y.comptime_block.block.tail.?.cast.ty));
    const orig_z = findLet(orig_body, "z").let_decl.init.?;
    const orig_inner = orig_z.comptime_block.block.tail.?.if_expr.branches[0].then.tail.?;
    try testing.expectEqualStrings("T", namedName(orig_inner.comptime_block.block.tail.?.cast.ty));
}
