//! Z semantic checker — name resolution, type checking, ownership/move,
//! borrow rules, error-union coverage, null safety, generic monomorphization.
//!
//! Fills a `types.Program` consumed by `codegen_c.zig`.
//! OWNER: semantics teammate.
//!
//! Design notes / M1 approximations (all documented in the completion report):
//!  * Two-phase checking: all top-level signatures and type layouts are
//!    collected before any function body is checked, so mutual recursion and
//!    forward references work.
//!  * Borrow tracking is statement-scoped (docs/m1-language.md §10.4): a borrow
//!    created in a statement expires at the end of that statement. If the
//!    borrow value is bound to a local (`let p = &mut x`) it escapes the
//!    statement and lives until the end of the enclosing block. This hybrid
//!    catches both "same-statement" and "cross-statement via binding" conflicts
//!    (docs/architecture.md §4) without a CFG/NLL analysis.
//!  * `!T` expressions must be consumed by `try`/`catch`/`match`/propagating
//!    `return`; statement-position error unions inside a block-level `try` are
//!    auto-propagated (E0601 otherwise).
//!  * Generic functions are fully monomorphized (RFC-0004): each distinct
//!    `(base_name, type_args)` gets a deep-cloned declaration via
//!    `instantiate.zig`, registered in `Program.fn_sigs` / `Program.instantiations`
//!    and checked with no substitution context, so every instantiation owns its
//!    AST nodes and `Program.expr_types` entries. Equivalent instantiations are
//!    deduplicated with `Program.findInstantiation`; call sites record the chosen
//!    mangled symbol in `Program.call_mangled`. Depth is bounded (E0509). Generic
//!    aggregates/methods and generic functions used as values remain E0500 (M2-3).
//!  * Generic aggregates/enums are monomorphized on demand (RFC-0005): a `Box<T>`
//!    type occurrence instantiates `Box$i32` via `instantiate.Env.structDecl`/
//!    `enumDecl`, registers Program.aggregates/enums + instantiations, then
//!    clones + checks each method (`Box$i32.get`). Struct initializers infer the
//!    instance from the expected type (E0502 when absent). Generic enums register
//!    through Program.enums only (`Instantiation.struct_decl = null`, frozen
//!    contract has no enum decl slot). Methods with their own type parameters,
//!    value params and turbofish remain E0500 (M2-4).
//!  * `dyn Interface` (RFC-0006): parsed as `Type.named{"dyn I"}`; resolveType
//!    records Program.dyn_interfaces (on-demand vtable), validates the interface
//!    is dyn-usable (E0706: no `Self` outside the receiver, no generic methods)
//!    and coercion (`&T`/`&mut T` where T implements I, or same dyn) is checked
//!    centrally in `expectValue` (E0705 for missing impl / concrete value).
//!    `fillImpl` fills Program.impls (E0704 duplicate impls) with methods in
//!    interface declaration order (`fn_key` = "Type.method"); interface method
//!    calls on a dyn receiver resolve against the interface declaration.
//!  * Comptime value parameters (RFC-0015): `comptime N: usize` parameters are
//!    classified per kind at instantiation (type args vs `.int_lit` values,
//!    E0202 on mismatch, E0500 on count/non-usize/missing-explicit); `[N]T`
//!    (`TypeRef.array_param`) resolves through the active value environment
//!    (E0201 when unknown). Value args participate in mangling/dedup
//!    (`Buf$i32$4` vs `Buf$i32$8`); `Instantiation.type_args` keeps TypeIds and
//!    the full generic order lives in `type_names` + the checker-side
//!    `comptime_inst_values` map (types.zig contract unchanged).
//!  * Explicit type arguments (RFC-0007): turbofish `f<T>(args)` resolves the
//!    full type-argument list (all-explicit or all-inferred; partial is E0500),
//!    `Type<T> { ... }` wins over the context type (E0202 on conflict), and
//!    `@sizeOf(T)` resolves a TypeRef. Methods with their own type parameters
//!    are monomorphized per call using a combined env (aggregate generics ++
//!    method generics); keys look like `Box$i32.with$str` and are recorded in
//!    Program.fn_sigs / instantiations / call_mangled.
//!  * Structured concurrency (RFC-0009 M2-9a): `scope { ... }` is a void
//!    block-like expression (E0714 when used as a value); `spawn f(args);` is
//!    legal only inside a scope (E0710), its callee must be a statically
//!    resolvable named function/method (E0713), and a fallible target requires
//!    the enclosing function to be fallible (E0711). `detach f(args);` works
//!    anywhere but the target must be non-fallible and return void (E0712).
//!    Arguments are checked/moved exactly like a normal call (generic calls
//!    fill Program.call_mangled).
//!  * Cross-module visibility (E0205) is checked when a symbol is accessed
//!    through an `import` alias; the AST carries no per-item module tag, so
//!    bare-name accesses inside one merged compilation unit are not checked.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");
const diag = @import("diag.zig");
const instantiate = @import("instantiate.zig");

const TypeId = types.TypeId;
const Span = diag.Span;

/// RFC-0004: max nesting depth of monomorphization before E0509.
const max_mono_depth: u32 = 64;
/// RFC-0004 M3-15: comptime evaluation step budget (per block).
const comptime_step_budget: u32 = 100_000;

/// RFC-0005 aggregate/enum cloning lives in instantiate.zig (frontend). Until it
/// lands, generic aggregate instantiation reports E0500 instead of failing to
/// compile; this comptime switch flips automatically when the API is added.
const has_aggregate_clone = @hasDecl(instantiate.Env, "structDecl") and @hasDecl(instantiate.Env, "enumDecl");

pub fn check(
    alloc: std.mem.Allocator,
    ctx: *types.TypeCtx,
    file: *ast.File,
    diags: *diag.DiagBag,
) !types.Program {
    var c = Checker{
        .alloc = alloc,
        .ctx = ctx,
        .diags = diags,
        .prog = types.Program.init(alloc, ctx),
        .scopes = std.ArrayList(Scope).init(alloc),
        .fn_stack = std.ArrayList(FnCtx).init(alloc),
        .imports = std.StringHashMap([]const u8).init(alloc),
        .visibility = std.StringHashMap(ast.Visibility).init(alloc),
        .fn_decls = std.StringHashMap(*const ast.FnDecl).init(alloc),
        .generic_fns = std.StringHashMap(*const ast.FnDecl).init(alloc),
        .agg_decls = std.StringHashMap(*const ast.StructDecl).init(alloc),
        .enum_decls = std.StringHashMap(*const ast.EnumDecl).init(alloc),
        .iface_decls = std.StringHashMap(*const ast.InterfaceDecl).init(alloc),
        .impl_decls = std.ArrayList(*const ast.ImplDecl).init(alloc),
        .const_decls = std.StringHashMap(*const ast.ConstDecl).init(alloc),
        .const_order = std.ArrayList(*const ast.ConstDecl).init(alloc),
        .shared_agg_names = std.StringHashMap(void).init(alloc),
        .shared_type_ids = std.AutoHashMap(TypeId, void).init(alloc),
        .const_scalars = std.StringHashMap(CtValue).init(alloc),
        .error_set_decls = std.StringHashMap(*const ast.ErrorSetDecl).init(alloc),
        .call_decls = std.AutoHashMap(*const ast.Expr, *const ast.FnDecl).init(alloc),
        .dyn_checked = std.StringHashMap(void).init(alloc),
        .generic_methods = std.StringHashMap(GenericMethodCtx).init(alloc),
        .comptime_inst_values = std.StringHashMap([]const u64).init(alloc),
        .prim_map = std.StringHashMap(types.TypeId).init(alloc),
        .in_progress = std.StringHashMap(void).init(alloc),
        .inst_stack = std.ArrayList([]const u8).init(alloc),
        .method_bodies = std.ArrayList(MethodBody).init(alloc),
        .pending_agg_bodies = std.ArrayList(PendingAggBody).init(alloc),
        .next_error_code = 1,
        .file_is_unsafe = file.is_unsafe,
    };
    defer c.deinit();
    try c.initPrims();
    try c.run(file);
    return c.prog;
}

// ---------------------------------------------------------------------------
// Scopes / symbols
// ---------------------------------------------------------------------------

const SymKind = enum { local, param, self_, const_ };

const Symbol = struct {
    name: []const u8,
    ty: TypeId,
    mutable: bool,
    kind: SymKind,
    moved: bool = false,
    move_span: Span = .{},
    // Borrow liveness. `stmt_*` borrows expire when the statement serial
    // advances; `block_*` borrows (escaped through a binding) live until the
    // declaring scope dies.
    block_mut_borrow: bool = false,
    block_shared_borrow: bool = false,
    mut_borrow_span: ?Span = null,
    shared_borrow_span: ?Span = null,
    stmt_serial: u64 = 0,
    stmt_mut_borrow: bool = false,
    stmt_shared_borrow: bool = false,
    borrow_report_serial: u64 = 0,
    /// Concrete error set of a catch-bound error value (RFC-0002); null = any.
    err_set: ?[]const u8 = null,
};

const Scope = struct {
    symbols: std.StringHashMap(*Symbol),
};

const FnCtx = struct {
    name: []const u8,
    ret: TypeId,
    is_fallible: bool,
    self_type: ?TypeId,
    subst: ?*std.StringHashMap(TypeId),
    /// Concrete error set declared by `Set!T` (RFC-0002); null = inferred/any.
    declared_set: ?[]const u8 = null,
};

const MethodBody = struct {
    decl: *const ast.FnDecl,
    self_type: TypeId,
};

/// A cloned generic-aggregate method whose body is checked after *all* top-level
/// declarations are collected. Instantiation can be triggered while building an
/// earlier function's signature (collectFns); checking the clone body eagerly
/// would resolve module-level externs/fns/consts declared later and fail with
/// spurious E0201 (cross-module generic aggregate methods, RFC-0010).
const PendingAggBody = struct {
    decl: *const ast.FnDecl,
    self_type: TypeId,
};

/// Context for a method that has its own type parameters (RFC-0007): the
/// aggregate instance arguments are needed to build the combined substitution
/// environment `agg.generics ++ method.generics`.
/// RFC-0004 M3-15: compile-time scalar value for `comptime { ... }`.
const CtValue = union(enum) {
    int: i128,
    boolean: bool,
    /// RFC-0004 M3-22: compile-time integer array (arena-owned). Mutable since
    /// M3-39 so `while` loops can fill programmatically generated tables.
    array: []i128,
    /// M3-36: compile-time string (arena-owned) — @typeName/@fieldName/@variantName.
    str: []const u8,
    void_,
};

const CtVar = struct {
    value: CtValue,
    mutable: bool,
};

const CtEnv = struct {
    scopes: std.ArrayList(std.StringHashMap(CtVar)),
    steps: u32 = 0,
    budget_hit: bool = false,
    block_span: Span = .{},
    /// Function-call return propagation (RFC-0004 M3-20).
    returned: bool = false,
    ret_value: CtValue = .void_,
    call_depth: u32 = 0,
};

/// RFC-0004 M3-20: maximum nested comptime function calls.
const comptime_call_depth_limit: u32 = 64;

const GenericMethodCtx = struct {
    decl: *const ast.FnDecl,
    agg_ty: TypeId,
    agg_mangled: []const u8,
    agg_generics: []const ast.GenericParam,
    agg_args: []const TypeId,
    /// Comptime value arguments of the aggregate instance (RFC-0015).
    agg_values: []const u64 = &.{},
};

/// One checked generic argument (RFC-0015): a type or a comptime value.
const GenericArg = union(enum) {
    type: TypeId,
    value: u64,
};

/// A checked generic-argument list with the mangled instance key.
const GenericArgList = struct {
    /// All arguments in generic-declaration order (types and values mixed).
    order: []const GenericArg,
    /// Type arguments only, in declaration order (Program.instantiations).
    type_ids: []const TypeId,
    /// Comptime value arguments only, in declaration order.
    values: []const u64,
    /// Display names for all parameters, in declaration order.
    names: []const []const u8,
    mangled: []const u8,
};

const BlockResult = struct {
    ty: TypeId,
    has_tail: bool,
    diverges: bool,
};

const LValue = struct {
    ty: TypeId,
    mutable: bool,
    root: ?*Symbol,
    valid: bool,
    /// The expression was already type-checked while analyzing the lvalue.
    checked: bool,
};

fn tagOf(t: types.Type) std.meta.Tag(types.Type) {
    return std.meta.activeTag(t);
}

/// Reference to the abstract error set carried by an error-typed value/expression
/// (RFC-0002). `types.Type` has no concrete-set variant (C ABI is unchanged), so
/// error-set provenance is tracked in checker side tables.
const ErrRef = union(enum) {
    /// Not an error value.
    none,
    /// Error value whose set could not be determined (inferred/any).
    any,
    /// Concrete error set by name.
    set: []const u8,
    /// One specific error value; `set` is null when it belongs to no/ambiguous set.
    variant: struct { set: ?[]const u8, name: []const u8 },
};

// ---------------------------------------------------------------------------
// Checker
// ---------------------------------------------------------------------------

const Checker = struct {
    alloc: std.mem.Allocator,
    ctx: *types.TypeCtx,
    diags: *diag.DiagBag,
    prog: types.Program,
    file: *ast.File = undefined,
    file_is_unsafe: bool = false,

    scopes: std.ArrayList(Scope),
    fn_stack: std.ArrayList(FnCtx),
    imports: std.StringHashMap([]const u8),
    visibility: std.StringHashMap(ast.Visibility),
    fn_decls: std.StringHashMap(*const ast.FnDecl),
    generic_fns: std.StringHashMap(*const ast.FnDecl),
    agg_decls: std.StringHashMap(*const ast.StructDecl),
    enum_decls: std.StringHashMap(*const ast.EnumDecl),
    iface_decls: std.StringHashMap(*const ast.InterfaceDecl),
    /// All top-level impl declarations (RFC-0019 / M3-3 constraint checking is
    /// phase-independent: it works even before fillTypes registers Program.impls).
    impl_decls: std.ArrayList(*const ast.ImplDecl),
    const_decls: std.StringHashMap(*const ast.ConstDecl),
    const_order: std.ArrayList(*const ast.ConstDecl),
    /// M3-35: language-level shared markers. `shared_agg_names` holds names of
    /// `shared class/struct` declarations; `shared_type_ids` holds type ids seen
    /// through a `shared T` type annotation.
    shared_agg_names: std.StringHashMap(void),
    shared_type_ids: std.AutoHashMap(TypeId, void),
    /// RFC-0004 M3-19: scalar values of module-level `const`s (int/bool) for
    /// comptime-block lookup. Only previously checked consts are present
    /// (source-order / "already defined" policy).
    const_scalars: std.StringHashMap(CtValue),
    error_set_decls: std.StringHashMap(*const ast.ErrorSetDecl),
    /// Error variant name -> declaring error set (M2-1 forbids cross-set duplicates).
    /// Call expression -> resolved function declaration, for error-set provenance.
    call_decls: std.AutoHashMap(*const ast.Expr, *const ast.FnDecl),
    /// Interfaces whose dyn-usability was already validated (one E0706 set each).
    dyn_checked: std.StringHashMap(void),
    /// "<agg-mangled>.<method>" -> instantiation context for generic methods.
    generic_methods: std.StringHashMap(GenericMethodCtx),
    /// RFC-0015: mangled instance name -> comptime value arguments (checker-side;
    /// types.zig Instantiation.type_args only carries TypeIds).
    comptime_inst_values: std.StringHashMap([]const u64),
    prim_map: std.StringHashMap(TypeId),
    in_progress: std.StringHashMap(void),
    /// Stack of mangled names currently being checked (E0509 chain diagnostics).
    inst_stack: std.ArrayList([]const u8),
    method_bodies: std.ArrayList(MethodBody),
    pending_agg_bodies: std.ArrayList(PendingAggBody),

    // Cached primitive type ids.
    t_unknown: TypeId = 0,
    t_void: TypeId = 0,
    t_bool: TypeId = 0,
    t_char: TypeId = 0,
    t_i32: TypeId = 0,
    t_i64: TypeId = 0,
    t_u8: TypeId = 0,
    t_u64: TypeId = 0,
    t_usize: TypeId = 0,
    t_f64: TypeId = 0,
    t_str: TypeId = 0,
    t_comptime_int: TypeId = 0,
    t_comptime_float: TypeId = 0,
    t_null: TypeId = 0,
    t_error: TypeId = 0,

    next_error_code: u32,
    stmt_serial: u64 = 0,
    in_try_block: u32 = 0,
    loop_depth: u32 = 0,
    /// RFC-0009: nesting depth of `scope { ... }` blocks (spawn legality).
    scope_depth: u32 = 0,
    unsafe_depth: u32 = 0,
    borrow_escape: bool = false,
    /// Active comptime value-parameter bindings (RFC-0015): name -> usize value.
    active_comptime: ?*std.StringHashMap(u64) = null,
    active_subst: ?*std.StringHashMap(TypeId) = null,
    cur_self_type: ?TypeId = null,
    generic_depth: u32 = 0,
    depth_limit_reported: bool = false,

    fn deinit(self: *Checker) void {
        for (self.scopes.items) |*s| s.symbols.deinit();
        self.scopes.deinit();
        self.fn_stack.deinit();
        self.imports.deinit();
        self.visibility.deinit();
        self.fn_decls.deinit();
        self.generic_fns.deinit();
        self.agg_decls.deinit();
        self.enum_decls.deinit();
        self.iface_decls.deinit();
        self.impl_decls.deinit();
        self.const_decls.deinit();
        self.const_order.deinit();
        self.shared_agg_names.deinit();
        self.shared_type_ids.deinit();
        self.const_scalars.deinit();
        self.error_set_decls.deinit();
        self.call_decls.deinit();
        self.dyn_checked.deinit();
        self.generic_methods.deinit();
        self.comptime_inst_values.deinit();
        self.prim_map.deinit();
        self.in_progress.deinit();
        self.inst_stack.deinit();
        self.method_bodies.deinit();
        self.pending_agg_bodies.deinit();
    }

    fn initPrims(self: *Checker) !void {
        self.t_unknown = types.unknown_type;
        self.t_void = try self.ctx.add(.void);
        self.t_bool = try self.ctx.add(.bool_);
        self.t_char = try self.ctx.add(.char_);
        self.t_i32 = try self.ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
        self.t_i64 = try self.ctx.add(.{ .int = .{ .bits = 64, .signed = true } });
        self.t_u8 = try self.ctx.add(.{ .int = .{ .bits = 8, .signed = false } });
        self.t_u64 = try self.ctx.add(.{ .int = .{ .bits = 64, .signed = false } });
        self.t_usize = self.t_u64;
        self.t_f64 = try self.ctx.add(.{ .float = .{ .bits = 64 } });
        self.t_str = try self.ctx.add(.str);
        self.t_comptime_int = try self.ctx.add(.comptime_int);
        self.t_comptime_float = try self.ctx.add(.comptime_float);
        self.t_null = try self.ctx.add(.null_type);
        self.t_error = try self.ctx.add(.{ .named = "error" });

        try self.prim_map.put("void", self.t_void);
        try self.prim_map.put("bool", self.t_bool);
        try self.prim_map.put("char", self.t_char);
        try self.prim_map.put("str", self.t_str);
        try self.prim_map.put("f32", try self.ctx.add(.{ .float = .{ .bits = 32 } }));
        try self.prim_map.put("f64", self.t_f64);
        const widths = [_]u16{ 8, 16, 32, 64 };
        const signed_names = [_][]const u8{ "i8", "i16", "i32", "i64" };
        const unsigned_names = [_][]const u8{ "u8", "u16", "u32", "u64" };
        for (widths, signed_names) |bits, name| {
            try self.prim_map.put(name, try self.ctx.add(.{ .int = .{ .bits = bits, .signed = true } }));
        }
        for (widths, unsigned_names) |bits, name| {
            try self.prim_map.put(name, try self.ctx.add(.{ .int = .{ .bits = bits, .signed = false } }));
        }
        // docs/m1-language.md §3: isize/usize map to ptrdiff_t/size_t; the frozen
        // types.Type has no dedicated variant, so they are modelled as 64-bit ints.
        try self.prim_map.put("isize", self.t_i64);
        try self.prim_map.put("usize", self.t_usize);
    }

    // -- diagnostics helpers ------------------------------------------------

    fn errf(self: *Checker, code: []const u8, span: Span, comptime fmt: []const u8, args: anytype) !void {
        try self.diags.errf(code, span, fmt, args);
    }

    fn describe(self: *Checker, id: TypeId) []const u8 {
        return self.ctx.describe(id);
    }

    // -- scope helpers ------------------------------------------------------

    fn pushScope(self: *Checker) void {
        self.scopes.append(.{ .symbols = std.StringHashMap(*Symbol).init(self.alloc) }) catch unreachable;
    }

    fn popScope(self: *Checker) void {
        var s = self.scopes.pop().?;
        s.symbols.deinit();
    }

    fn declareSymbol(self: *Checker, name: []const u8, ty: TypeId, mutable: bool, kind: SymKind, span: Span) !*Symbol {
        const scope = &self.scopes.items[self.scopes.items.len - 1];
        if (scope.symbols.contains(name)) {
            try self.errf("E0201", span, "duplicate local '{s}' in this scope; rename or move it to an inner scope", .{name});
        }
        const sym = try self.alloc.create(Symbol);
        sym.* = .{ .name = name, .ty = ty, .mutable = mutable, .kind = kind };
        try scope.symbols.put(name, sym);
        return sym;
    }

    fn lookupSymbol(self: *Checker, name: []const u8) ?*Symbol {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].symbols.get(name)) |sym| return sym;
        }
        return null;
    }

    fn currentFn(self: *Checker) ?*FnCtx {
        if (self.fn_stack.items.len == 0) return null;
        return &self.fn_stack.items[self.fn_stack.items.len - 1];
    }

    fn curSelfType(self: *Checker) ?TypeId {
        if (self.cur_self_type) |t| return t;
        if (self.currentFn()) |f| return f.self_type;
        return self.cur_self_type;
    }

    fn isUnsafeContext(self: *Checker) bool {
        return self.file_is_unsafe or self.unsafe_depth > 0;
    }

    /// Inside a block-level `try { ... }` every fallible call is wrapped in an
    /// implicit `try` (docs/m1-language.md §8). Returns the payload type when
    /// that auto-propagation applies (checking RFC-0002 error-set membership).
    fn autoPropagated(self: *Checker, e: *const ast.Expr, ty: TypeId) !?TypeId {
        if (self.in_try_block == 0) return null;
        const t = self.ctx.get(ty);
        if (tagOf(t) == .error_union) {
            try self.checkErrorPropagation(e, ast.exprSpan(e), "implicit propagation inside a block-level `try`");
            return t.error_union;
        }
        return null;
    }

    fn requireUnsafeForExpr(self: *Checker, e: ?*const ast.Expr, span: Span, what: []const u8) !void {
        if (e) |ex| {
            if (ex.* == .unsafe_block) return; // `unsafe { &x }` carries the gate
        }
        _ = try self.requireUnsafe(span, what);
    }

    fn requireUnsafe(self: *Checker, span: Span, what: []const u8) !bool {
        if (self.isUnsafeContext()) return true;
        try self.errf("E0701", span, "{s} requires an `unsafe` context; use `unsafe {{ ... }}` or add `#![unsafe]` to the module", .{what});
        return false;
    }

    // -- primitive / type helpers ------------------------------------------

    fn valueExpected(self: *Checker, expected: ?TypeId) ?TypeId {
        const e = expected orelse return null;
        const t = self.ctx.get(e);
        return switch (t) {
            .error_union => t.error_union,
            .optional => t.optional,
            else => e,
        };
    }

    fn isVoidLike(self: *Checker, id: TypeId) bool {
        const t = self.ctx.get(id);
        return switch (t) {
            .void => true,
            .error_union => tagOf(self.ctx.get(t.error_union)) == .void,
            else => false,
        };
    }

    fn isErrorType(self: *Checker, id: TypeId) bool {
        if (id == self.t_error) return true;
        const t = self.ctx.get(id);
        return tagOf(t) == .named and std.mem.eql(u8, t.named, "error");
    }

    fn errorLitOf(self: *Checker, e: *const ast.Expr) ?[]const u8 {
        _ = self;
        return switch (e.*) {
            .ident => |x| if (std.mem.startsWith(u8, x.name, "error.")) x.name["error.".len..] else null,
            .field => |x| blk: {
                switch (x.obj.*) {
                    .ident => |id| {
                        if (std.mem.eql(u8, id.name, "error")) break :blk x.name;
                    },
                    else => {},
                }
                break :blk null;
            },
            else => null,
        };
    }

    fn isErrorValueExpr(self: *Checker, e: *const ast.Expr) bool {
        return self.errorLitOf(e) != null;
    }

    const ErrorVariantLookup = struct {
        known: bool = false,
        ambiguous: bool = false,
        payload: ?TypeId = null,
        set: ?[]const u8 = null,
    };

    /// Find an error variant across declared error sets. M2 allows the same
    /// variant name in different sets; differing payload types are ambiguous.
    fn lookupErrorVariantPayload(self: *Checker, name: []const u8) ErrorVariantLookup {
        var out = ErrorVariantLookup{};
        var it = self.prog.error_sets.iterator();
        while (it.next()) |entry| {
            const info = entry.value_ptr.*;
            for (info.variants) |v| {
                if (!std.mem.eql(u8, v.name, name)) continue;
                if (!out.known) {
                    out.known = true;
                    out.payload = v.payload;
                    out.set = info.name;
                } else if (out.payload != v.payload) {
                    out.ambiguous = true;
                }
            }
        }
        return out;
    }

    fn isErrorPayloadType(self: *Checker, t: TypeId) bool {
        const ty = self.ctx.get(t);
        return switch (ty) {
            .bool_, .str, .char_ => true,
            .int => |i| i.bits == 32 or i.bits == 64,
            .float => |f| f.bits == 64,
            else => false,
        };
    }

    const PayloadLayout = struct { size: u32, alignment: u32 };

    fn payloadAlignUp(n: u32, a: u32) u32 {
        if (a <= 1) return n;
        return (n + a - 1) / a * a;
    }

    /// Conservative layout for a flat scalar aggregate payload (RFC error payload
    /// M3-28): scalars, fixed arrays of scalars, and structs whose fields are
    /// scalars/arrays (no nested structs, pointers, str fields). Returns null
    /// when the type is not such a layout.
    fn errorPayloadLayout(self: *Checker, t: TypeId, depth: u32) ?PayloadLayout {
        if (depth > 8) return null;
        const ty = self.ctx.get(t);
        return switch (ty) {
            .bool_, .char_ => .{ .size = 1, .alignment = 1 },
            .int => |i| .{ .size = @intCast(i.bits / 8), .alignment = @intCast(@min(i.bits / 8, 8)) },
            .float => |f| .{ .size = @intCast(f.bits / 8), .alignment = @intCast(@min(f.bits / 8, 8)) },
            .array => |a| blk: {
                const el = self.errorPayloadLayout(a.elem, depth + 1) orelse break :blk null;
                const total_i = @as(u64, a.len) * @as(u64, el.size);
                if (total_i > 16) break :blk null;
                break :blk .{ .size = @intCast(total_i), .alignment = el.alignment };
            },
            .named => |n| blk: {
                // Only the top-level payload may be a struct; nested aggregates
                // inside fields are "complex nesting" (M4).
                if (depth > 0) break :blk null;
                const sd = self.agg_decls.get(n) orelse break :blk null;
                if (sd.generics.len > 0) break :blk null;
                var offset: u32 = 0;
                var max_align: u32 = 1;
                for (sd.fields) |fd| {
                    const ft = self.resolveType(fd.ty, fd.span) catch break :blk null;
                    const fl = self.errorPayloadLayout(ft, depth + 1) orelse break :blk null;
                    offset = payloadAlignUp(offset, fl.alignment);
                    offset += fl.size;
                    if (offset > 16) break :blk null;
                    if (fl.alignment > max_align) max_align = fl.alignment;
                }
                const total = payloadAlignUp(offset, max_align);
                if (total > 16) break :blk null;
                break :blk .{ .size = total, .alignment = max_align };
            },
            else => null,
        };
    }

    const TypeLayout = struct { size: u64, alignment: u32 };

    fn typeLayoutAlignUp(n: u64, a: u32) u64 {
        if (a <= 1) return n;
        return (n + a - 1) / a * a;
    }

    /// RFC-0004 M3-33: conservative C-compatible layout for `@sizeOf`/`@alignOf`
    /// on comptime reflection. Returns null for types whose layout is not
    /// supported (void, optional, error union, interfaces, unknown, ...).
    fn typeLayout(self: *Checker, t: TypeId, depth: u32) ?TypeLayout {
        if (depth > 32) return null;
        const ty = self.ctx.get(t);
        return switch (ty) {
            .bool_, .char_ => .{ .size = 1, .alignment = 1 },
            .int => |i| blk: {
                const bytes: u64 = @intCast(i.bits / 8);
                if (bytes == 0 or bytes > 16) break :blk null;
                break :blk .{ .size = bytes, .alignment = @intCast(bytes) };
            },
            .float => |f| blk: {
                const bytes: u64 = @intCast(f.bits / 8);
                if (bytes == 0 or bytes > 16) break :blk null;
                break :blk .{ .size = bytes, .alignment = @intCast(bytes) };
            },
            .comptime_int, .comptime_float => null,
            .str => .{ .size = 16, .alignment = 8 }, // ptr + len
            .slice => .{ .size = 16, .alignment = 8 },
            .ptr, .raw_ptr, .many_ptr => .{ .size = 8, .alignment = 8 },
            .func => .{ .size = 8, .alignment = 8 }, // function pointer
            .array => |a| blk: {
                const el = self.typeLayout(a.elem, depth + 1) orelse break :blk null;
                break :blk .{ .size = a.len * el.size, .alignment = el.alignment };
            },
            .named => |n| self.namedTypeLayout(n, depth),
            else => null,
        };
    }

    fn namedTypeLayout(self: *Checker, n: []const u8, depth: u32) ?TypeLayout {
        if (std.mem.startsWith(u8, n, "dyn ")) return .{ .size = 16, .alignment = 8 };
        if (self.prog.enums.get(n)) |_| return .{ .size = 4, .alignment = 4 }; // C enum (int)
        const ai = self.prog.aggregates.get(n) orelse return null;
        if (ai.generics.len > 0) return null;
        switch (ai.kind) {
            .union_ => {
                var size: u64 = 0;
                var alignment: u32 = 1;
                for (ai.fields) |f| {
                    const fl = self.typeLayout(f.ty, depth + 1) orelse return null;
                    if (fl.size > size) size = fl.size;
                    if (fl.alignment > alignment) alignment = fl.alignment;
                }
                return .{ .size = typeLayoutAlignUp(size, alignment), .alignment = alignment };
            },
            .struct_, .class => {
                var offset: u64 = 0;
                var alignment: u32 = 1;
                for (ai.fields) |f| {
                    const fl = self.typeLayout(f.ty, depth + 1) orelse return null;
                    offset = typeLayoutAlignUp(offset, fl.alignment);
                    offset += fl.size;
                    if (fl.alignment > alignment) alignment = fl.alignment;
                }
                return .{ .size = typeLayoutAlignUp(offset, alignment), .alignment = alignment };
            },
        }
    }

    /// M3-33 `@typeKind(T)` codes (documented; stable for e2e):
    /// 0 int, 1 float, 2 bool, 3 char, 4 str, 5 struct (struct/union/class),
    /// 6 enum, 7 array, 8 pointer (ptr/raw_ptr/many_ptr/slice/fn),
    /// 9 interface/dyn, 10 other (optional/error-union/void/unknown).
    fn typeKindCode(self: *Checker, t: TypeId) u8 {
        const ty = self.ctx.get(t);
        return switch (ty) {
            .int, .comptime_int => 0,
            .float, .comptime_float => 1,
            .bool_ => 2,
            .char_ => 3,
            .str => 4,
            .ptr, .raw_ptr, .many_ptr, .slice, .func => 8,
            .array => 7,
            .named => |n| blk: {
                if (std.mem.startsWith(u8, n, "dyn ")) break :blk 9;
                if (self.prog.enums.get(n)) |_| break :blk 6;
                if (self.prog.interfaces.get(n)) |_| break :blk 9;
                if (self.prog.aggregates.get(n)) |_| break :blk 5;
                break :blk 10;
            },
            else => 10,
        };
    }

    /// True when the payload type is ABI-supported: scalars/str as before, or a
    /// flat scalar aggregate whose conservative layout is <= 16 bytes.
    fn checkErrorPayloadType(self: *Checker, t: TypeId, span: Span) !bool {
        if (self.isErrorPayloadType(t)) return true;
        if (self.errorPayloadLayout(t, 0)) |layout| {
            if (layout.size <= 16) return true;
        }
        try self.errf("E0606", span, "error payload type '{s}' is not supported: payload type too large or not a flat scalar aggregate (<=16 bytes, M4)", .{self.describe(t)});
        return false;
    }

    /// Bare `error.X` (no call) for a payload variant is a missing-payload error.
    fn checkBareErrorPayload(self: *Checker, name: []const u8, span: Span) !void {
        const lk = self.lookupErrorVariantPayload(name);
        if (lk.known and !lk.ambiguous and lk.payload != null) {
            try self.errf("E0606", span, "error variant '{s}' has a payload of type '{s}'; construct it as `error.{s}(value)`", .{ name, self.describe(lk.payload.?), name });
        }
    }

    /// `error.X(expr)` construction (parser represents it as a call whose callee
    /// is the `error.X` identifier).
    fn errorPayloadCallType(self: *Checker, call: anytype, name: []const u8, expected: ?TypeId, span: Span) !TypeId {
        _ = try self.registerError(name);
        const args = call.args;
        // Variant must belong to the current function's concrete error set
        // (existing E0606 rule).
        try self.checkErrorLiteralMembership(name, span);
        const fn_ctx = self.currentFn();
        const declared_set: ?[]const u8 = if (fn_ctx) |f| f.declared_set else null;
        var known = false;
        var payload_ty: ?TypeId = null;
        if (declared_set) |sname| {
            if (self.prog.error_sets.get(sname)) |info| {
                for (info.variants) |v| {
                    if (std.mem.eql(u8, v.name, name)) {
                        known = true;
                        payload_ty = v.payload;
                        break;
                    }
                }
            }
        }
        if (!known) {
            const lk = self.lookupErrorVariantPayload(name);
            if (lk.ambiguous) {
                try self.errf("E0606", span, "error variant '{s}' is declared with different payload types across error sets; match/construct it through a value whose error set is known", .{name});
                for (args) |arg| _ = try self.checkExpr(arg, null);
                return self.errorLitType(name, expected, span);
            }
            if (lk.known) {
                known = true;
                payload_ty = lk.payload;
            }
        }
        if (!known) {
            if (args.len > 0) {
                try self.errf("E0606", span, "cannot attach a payload to unknown error variant '{s}'; declare it as `error Set {{ {s}: T }}`", .{ name, name });
                for (args) |arg| _ = try self.checkExpr(arg, null);
            }
            return self.errorLitType(name, expected, span);
        }
        if (payload_ty == null) {
            if (args.len > 0) {
                try self.errf("E0606", span, "error variant '{s}' has no payload but {d} argument(s) were given", .{ name, args.len });
                for (args) |arg| _ = try self.checkExpr(arg, null);
            }
            return self.errorLitType(name, expected, span);
        }
        const pt = payload_ty.?;
        if (args.len != 1) {
            try self.errf("E0606", span, "error variant '{s}' has payload of type '{s}' and requires exactly 1 argument, found {d}", .{ name, self.describe(pt), args.len });
            for (args) |arg| _ = try self.checkExpr(arg, null);
            return self.errorLitType(name, expected, span);
        }
        const vt = try self.checkExpr(args[0], pt);
        if (vt != types.unknown_type and !self.typesCompatible(vt, pt)) {
            try self.errf("E0606", ast.exprSpan(args[0]), "payload for error variant '{s}' expects type '{s}', found '{s}'", .{ name, self.describe(pt), self.describe(vt) });
        } else {
            try self.consumeValue(args[0], vt, ast.exprSpan(args[0]));
        }
        return self.errorLitType(name, expected, span);
    }

    /// Resolve a `match` arm's payload binding type for an error variant.
    fn checkErrorMatchBinding(self: *Checker, p: anytype, ref: ErrRef) !void {
        const bname = p.binding orelse return;
        var set_name: ?[]const u8 = null;
        switch (ref) {
            .set => |s| set_name = s,
            .variant => |v| set_name = v.set,
            else => {},
        }
        var known = false;
        var payload: ?TypeId = null;
        if (set_name) |sname| {
            if (self.prog.error_sets.get(sname)) |info| {
                for (info.variants) |v| {
                    if (std.mem.eql(u8, v.name, p.name)) {
                        known = true;
                        payload = v.payload;
                        break;
                    }
                }
            }
        }
        if (!known) {
            const lk = self.lookupErrorVariantPayload(p.name);
            if (lk.known) {
                known = true;
                payload = lk.payload;
            } else if (lk.ambiguous) {
                try self.errf("E0606", p.span, "cannot determine the payload type of error variant '{s}' (declared with different payload types across error sets); match through a value of a concrete error set", .{p.name});
                return;
            }
        }
        if (!known) {
            try self.errf("E0606", p.span, "cannot determine the payload type of error variant '{s}'; no error set declares it", .{p.name});
            return;
        }
        if (payload) |pt| {
            _ = try self.declareSymbol(bname, pt, false, .local, p.span);
        } else {
            try self.errf("E0606", p.span, "error variant '{s}' has no payload; remove the binding '({s})'", .{ p.name, bname });
        }
    }

    fn registerError(self: *Checker, name: []const u8) !u32 {
        if (self.prog.error_names.get(name)) |code| return code;
        const code = self.next_error_code;
        self.next_error_code += 1;
        try self.prog.error_names.put(name, code);
        return code;
    }

    fn errorUnionUnknown(self: *Checker) !TypeId {
        return self.ctx.add(.{ .error_union = types.unknown_type });
    }

    // -- concrete error sets (RFC-0002) ------------------------------------

    /// Error-set provenance of a value without emitting diagnostics.
    fn errRefOfExpr(self: *Checker, e: *const ast.Expr) ErrRef {
        if (self.errorLitOf(e)) |name| return self.errRefOfVariant(name);
        return switch (e.*) {
            .ident => |x| blk: {
                const sym = self.lookupSymbol(x.name) orelse break :blk .any;
                if (!self.isErrorType(sym.ty)) break :blk .none;
                if (sym.err_set) |s| break :blk .{ .set = s };
                break :blk .any;
            },
            .call => |x| blk: {
                _ = x;
                if (self.call_decls.get(e)) |decl| break :blk self.errRefOfDecl(decl);
                break :blk .any;
            },
            .try_expr => |x| self.errRefOfExpr(x.operand),
            .block => |b| if (b.tail) |t| self.errRefOfExpr(t) else .none,
            .unsafe_block => |u| if (u.block.tail) |t| self.errRefOfExpr(t) else .none,
            .catch_expr => .none,
            else => .any,
        };
    }

    fn errRefOfDecl(self: *Checker, decl: *const ast.FnDecl) ErrRef {
        _ = self;
        const r = decl.ret orelse return .none;
        return switch (r.*) {
            .error_set_union => |x| .{ .set = x.set },
            .error_union => .any,
            else => .none,
        };
    }

    fn errRefOfVariant(self: *Checker, name: []const u8) ErrRef {
        var found: ?[]const u8 = null;
        var count: usize = 0;
        var it = self.prog.error_sets.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.contains(name)) {
                count += 1;
                found = entry.value_ptr.*.name;
            }
        }
        if (count == 1) return .{ .variant = .{ .set = found, .name = name } };
        return .{ .variant = .{ .set = null, .name = name } };
    }

    /// Resolve the error set of a `match error.NAME` subject (E0607 if unknown/ambiguous).
    fn errRefOfMatchVariant(self: *Checker, name: []const u8, span: Span) !ErrRef {
        var found: ?[]const u8 = null;
        var second: ?[]const u8 = null;
        var it = self.prog.error_sets.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.contains(name)) {
                if (found == null) {
                    found = entry.value_ptr.*.name;
                } else {
                    second = entry.value_ptr.*.name;
                }
            }
        }
        if (found == null) {
            try self.errf("E0607", span, "cannot determine the error set of 'error.{s}'; declare it in an `error` set", .{name});
            return .{ .variant = .{ .set = null, .name = name } };
        }
        if (second != null) {
            try self.errf("E0607", span, "cannot determine the error set of 'error.{s}': it is declared in multiple error sets ('{s}', '{s}'); match the error value through a binding (`match err`) instead", .{ name, found.?, second.? });
            return .{ .variant = .{ .set = null, .name = name } };
        }
        return .{ .variant = .{ .set = found, .name = name } };
    }

    /// Propagating a value into a function annotated `Set!T` requires errors(value) ⊆ Set.
    fn checkErrorPropagation(self: *Checker, e: *const ast.Expr, span: Span, what: []const u8) !void {
        const fn_ctx = self.currentFn() orelse return;
        const dst = fn_ctx.declared_set orelse return;
        const dst_info = self.prog.error_sets.get(dst) orelse return;
        switch (self.errRefOfExpr(e)) {
            .none, .any => return,
            .set => |src| try self.checkErrorSetSubset(src, dst, span, what, fn_ctx.name),
            .variant => |v| {
                if (dst_info.contains(v.name)) return;
                try self.errf("E0606", span, "{s} propagates error '{s}' which is not a member of error set '{s}' declared by function '{s}'", .{ what, v.name, dst, fn_ctx.name });
            },
        }
    }

    fn checkErrorSetSubset(self: *Checker, src: []const u8, dst: []const u8, span: Span, what: []const u8, fn_name: []const u8) !void {
        if (std.mem.eql(u8, src, dst)) return;
        const src_info = self.prog.error_sets.get(src) orelse return;
        const dst_info = self.prog.error_sets.get(dst) orelse return;
        var missing = std.ArrayList(u8).init(self.alloc);
        defer missing.deinit();
        for (src_info.variants) |v| {
            if (!dst_info.contains(v.name)) {
                if (missing.items.len > 0) try missing.appendSlice(", ");
                try missing.appendSlice(v.name);
            }
        }
        if (missing.items.len == 0) return;
        try self.errf("E0606", span, "{s} can propagate error(s) {s} from error set '{s}' which are not in error set '{s}' declared by function '{s}'; widen the return type or handle them with `catch`", .{ what, missing.items, src, dst, fn_name });
    }

    /// `return error.X;` in a `Set!T` function requires X ∈ Set.
    fn checkErrorLiteralMembership(self: *Checker, name: []const u8, span: Span) !void {
        const fn_ctx = self.currentFn() orelse return;
        const dst = fn_ctx.declared_set orelse return;
        const info = self.prog.error_sets.get(dst) orelse return;
        if (info.contains(name)) return;
        try self.errf("E0606", span, "error '{s}' is not a member of error set '{s}' declared by function '{s}'; add it to the set or handle it with `catch`", .{ name, dst, fn_ctx.name });
    }

    fn addType(self: *Checker, t: types.Type) !TypeId {
        return self.ctx.add(t);
    }

    fn isCopyType(self: *Checker, id: TypeId) bool {
        return self.isCopyDepth(id, 0);
    }

    // -- Send/Sync minimal approximation (§4.3.4, E0702) --------------------

    fn isSendHandleClassName(name: []const u8) bool {
        const base = if (std.mem.indexOfScalar(u8, name, '$')) |i| name[0..i] else name;
        // Channel owns synchronized runtime state; its handle is safe to move.
        return std.mem.eql(u8, base, "Channel");
    }

    /// M3-35: `shared class C`/`shared struct S` declarations, or generic
    /// instances of such declarations (`C$i32`).
    fn isSharedTypeName(self: *Checker, name: []const u8) bool {
        if (self.shared_agg_names.contains(name)) return true;
        const base = if (std.mem.indexOfScalar(u8, name, '$')) |i| name[0..i] else name;
        return self.shared_agg_names.contains(base);
    }

    fn isSendNamed(self: *Checker, name: []const u8, depth: u32, shared: bool) bool {
        if (std.mem.startsWith(u8, name, "dyn ")) return false;
        const is_shared = shared or self.isSharedTypeName(name);
        if (self.prog.aggregates.get(name)) |agg| {
            // Non-shared class values cannot move across threads by value;
            // only the synchronized Channel handle is an exception. A `shared`
            // class/struct may move, but its fields must be Send (value) or
            // Sync (shared reference): mutable/raw pointers are rejected, `str`
            // is fine, nested aggregates are checked recursively.
            if (!is_shared and agg.kind == .class) return isSendHandleClassName(name);
            for (agg.fields) |f| {
                const ok = if (is_shared) self.isSendShared(f.ty, depth + 1) else self.isSendValue(f.ty, depth + 1);
                if (!ok) return false;
            }
            return true;
        }
        if (self.prog.enums.get(name)) |en| {
            for (en.variants) |v| {
                if (v.payload) |pt| {
                    const ok = if (is_shared) self.isSendShared(pt, depth + 1) else self.isSendValue(pt, depth + 1);
                    if (!ok) return false;
                }
            }
            return true;
        }
        return true; // unknown named type: do not spam E0702
    }

    /// Value moved into a spawned task (spawn/detach argument).
    fn isSendValue(self: *Checker, id: TypeId, depth: u32) bool {
        if (depth > 32) return false;
        const t = self.ctx.get(id);
        return switch (t) {
            .unknown, .void, .bool_, .char_, .int, .float, .str, .comptime_int, .comptime_float, .null_type, .func => true,
            .ptr => |p| !p.mutable and self.isSendShared(p.child, depth + 1),
            .raw_ptr, .many_ptr, .slice => false,
            .optional => |c| self.isSendValue(c, depth + 1),
            .error_union => |c| self.isSendValue(c, depth + 1),
            .array => |a| self.isSendValue(a.elem, depth + 1),
            .named => |n| self.isSendNamed(n, depth, self.shared_type_ids.contains(id)),
        };
    }

    /// Pointee of an immutable `&T` shared across tasks (Sync approximation).
    fn isSendShared(self: *Checker, id: TypeId, depth: u32) bool {
        if (depth > 32) return false;
        const t = self.ctx.get(id);
        return switch (t) {
            .unknown, .void, .bool_, .char_, .int, .float, .str, .comptime_int, .comptime_float, .null_type, .func => true,
            .ptr => |p| !p.mutable and self.isSendShared(p.child, depth + 1),
            .raw_ptr, .many_ptr, .slice => false,
            .optional => |c| self.isSendShared(c, depth + 1),
            .error_union => |c| self.isSendShared(c, depth + 1),
            .array => |a| self.isSendShared(a.elem, depth + 1),
            .named => |n| self.isSendNamed(n, depth, true),
        };
    }

    fn sendRejectHint(self: *Checker, id: TypeId) []const u8 {
        const t = self.ctx.get(id);
        return switch (t) {
            .ptr => |p| if (p.mutable) "`&mut T` is not Send; transfer ownership through a Channel/Atomic or pass an immutable `&T` reference" else "the referenced value is not Sync (contains `&mut`/raw pointers/`dyn`/mutable slices)",
            .raw_ptr, .many_ptr => "raw pointers are not Send; use a Channel/Atomic or an immutable reference",
            .slice => "slices are mutable views and are not Send; use `str`, an array, or a Channel",
            .named => |n| blk: {
                if (std.mem.startsWith(u8, n, "dyn ")) break :blk "`dyn` trait objects are not Send/Sync in M2; use a concrete type or a Channel";
                if (self.prog.aggregates.get(n)) |agg| {
                    if (agg.kind == .class) break :blk "class values cannot be moved across threads by value; pass `&value` with synchronization, use a `Channel<T>`, or `detach` with a documented contract";
                }
                break :blk "the aggregate contains a non-Send field";
            },
            else => "move a Send value (scalar/str/immutable reference/array/Send aggregate) or transfer ownership through a Channel",
        };
    }

    fn checkSpawnArgSend(self: *Checker, call_expr: *const ast.Expr, word: []const u8) !void {
        const call = switch (call_expr.*) {
            .call => |c| c,
            else => return,
        };
        const fname = simpleCalleeName(call.callee);
        for (call.args, 0..) |arg, i| {
            const ty = self.prog.typeOf(arg);
            if (ty == types.unknown_type) continue;
            if (self.isSendValue(ty, 0)) continue;
            try self.errf("E0702", ast.exprSpan(arg), "argument {d} of `{s} {s}(...)` has type '{s}' which is not Send: {s}", .{ i + 1, word, fname, self.describe(ty), self.sendRejectHint(ty) });
        }
    }

    fn isCopyDepth(self: *Checker, id: TypeId, depth: u32) bool {
        if (depth > 32) return false;
        const t = self.ctx.get(id);
        return switch (t) {
            .unknown, .void, .bool_, .char_, .int, .float, .str, .many_ptr, .ptr, .raw_ptr, .func, .comptime_int, .comptime_float, .null_type, .slice => true,
            .array => |a| self.isCopyDepth(a.elem, depth + 1),
            .optional => |inner| self.isCopyDepth(inner, depth + 1),
            .error_union => |inner| self.isCopyDepth(inner, depth + 1),
            .named => |n| blk: {
                // RFC-0006: `dyn Interface` is a non-owning fat pointer (Copy).
                if (std.mem.startsWith(u8, n, "dyn ")) break :blk true;
                if (self.prog.aggregates.get(n)) |agg| {
                    if (agg.kind == .class) break :blk false;
                    // RAII: a destructor gives the aggregate linear ownership
                    // even when all of its fields are scalar/Copy. Otherwise
                    // `let b = a` would leave two scope-exit destructors for one
                    // allocation and the backend ownership guard could not help.
                    if (agg.methods.get("deinit") != null) break :blk false;
                    for (agg.fields) |f| {
                        if (!self.isCopyDepth(f.ty, depth + 1)) break :blk false;
                    }
                    break :blk true;
                }
                if (self.prog.enums.get(n)) |en| {
                    for (en.variants) |v| {
                        if (v.payload) |p| {
                            if (!self.isCopyDepth(p, depth + 1)) break :blk false;
                        }
                    }
                    break :blk true;
                }
                break :blk false;
            },
        };
    }

    fn numericTag(self: *Checker, id: TypeId) ?std.meta.Tag(types.Type) {
        const t = self.ctx.get(id);
        return switch (t) {
            .int, .comptime_int, .float, .comptime_float => tagOf(t),
            else => null,
        };
    }

    fn isIntegerType(self: *Checker, id: TypeId) bool {
        const t = self.ctx.get(id);
        return tagOf(t) == .int or tagOf(t) == .comptime_int;
    }

    fn isNumericType(self: *Checker, id: TypeId) bool {
        return self.numericTag(id) != null;
    }

    fn typesCompatible(self: *Checker, a: TypeId, b: TypeId) bool {
        if (a == b) return true;
        if (a == types.unknown_type or b == types.unknown_type) return true;
        const ta = self.ctx.get(a);
        const tb = self.ctx.get(b);
        if (tagOf(ta) == .comptime_int and tagOf(tb) == .int) return true;
        if (tagOf(tb) == .comptime_int and tagOf(ta) == .int) return true;
        if (tagOf(ta) == .comptime_float and tagOf(tb) == .float) return true;
        if (tagOf(tb) == .comptime_float and tagOf(ta) == .float) return true;
        if (tagOf(ta) == .str and tagOf(tb) == .slice) return tb.slice == self.t_u8;
        if (tagOf(tb) == .str and tagOf(ta) == .slice) return ta.slice == self.t_u8;
        return false;
    }

    fn aggregateNameOf(self: *Checker, id: TypeId) ?[]const u8 {
        const t = self.ctx.get(id);
        return switch (t) {
            .named => |n| if (self.prog.aggregates.contains(n)) n else null,
            .ptr => |p| self.aggregateNameOf(p.child),
            .raw_ptr => |p| self.aggregateNameOf(p.child),
            else => null,
        };
    }

    fn pointerMutability(self: *Checker, id: TypeId) ?bool {
        const t = self.ctx.get(id);
        return switch (t) {
            .ptr => |p| p.mutable,
            .raw_ptr => |p| p.mutable,
            .many_ptr => false,
            else => null,
        };
    }

    fn fieldTypeOf(self: *Checker, ty: TypeId, name: []const u8) ?TypeId {
        var t = self.ctx.get(ty);
        switch (t) {
            .ptr => |p| t = self.ctx.get(p.child),
            .raw_ptr => |p| t = self.ctx.get(p.child),
            .many_ptr => |child| t = self.ctx.get(child),
            else => {},
        }
        if (tagOf(t) != .named) return null;
        const agg = self.prog.aggregates.get(t.named) orelse return null;
        const idx = agg.fieldIndex(name) orelse return null;
        return agg.fields[idx].ty;
    }

    fn findMethodDecl(self: *Checker, ty: TypeId, name: []const u8) ?*const ast.FnDecl {
        const agg_name = self.aggregateNameOf(ty) orelse return null;
        const agg = self.prog.aggregates.get(agg_name) orelse return null;
        return agg.methods.get(name);
    }

    fn methodSelfTypeId(self: *Checker, base_ty: TypeId) !TypeId {
        const agg_name = self.aggregateNameOf(base_ty) orelse return types.unknown_type;
        return self.ctx.add(.{ .named = agg_name });
    }

    fn funcTypeOfSig(self: *Checker, sig: types.FnSig) !TypeId {
        var params = try self.alloc.alloc(TypeId, sig.params.len);
        for (sig.params, 0..) |p, i| params[i] = p.ty;
        return self.ctx.add(.{ .func = .{ .params = params, .ret = sig.ret } });
    }

    // -- type resolution ----------------------------------------------------

    fn resolveType(self: *Checker, ref: *const ast.TypeRef, span: Span) anyerror!TypeId {
        switch (ref.*) {
            .named => |n| {
                if (n.shared) {
                    var inner = ast.TypeRef{ .named = .{ .name = n.name, .args = n.args, .shared = false } };
                    const inner_id = try self.resolveType(&inner, span);
                    if (inner_id != types.unknown_type) try self.shared_type_ids.put(inner_id, {});
                    return inner_id;
                }
                if (self.lookupSubst(n.name)) |id| return id;
                if (std.mem.eql(u8, n.name, "Self")) {
                    if (self.curSelfType()) |st| return st;
                    try self.errf("E0201", span, "'Self' is only valid inside a method or impl/interface declaration", .{});
                    return self.t_unknown;
                }
                if (std.mem.startsWith(u8, n.name, "dyn ")) {
                    const base = n.name["dyn ".len..];
                    var iface_name: []const u8 = base;
                    if (n.args.len > 0) {
                        // RFC-0019: `dyn Container<i32>` -> dyn Container$i32.
                        iface_name = (try self.instantiateGenericInterface(base, n.args, span)) orelse return self.t_unknown;
                    } else {
                        if (self.iface_decls.get(base)) |d| {
                            if (d.generics.len > 0) {
                                try self.errf("E0500", span, "generic interface '{s}' requires type arguments in `dyn {s}<...>`", .{ base, base });
                                return self.t_unknown;
                            }
                        }
                        if (!self.prog.interfaces.contains(iface_name)) {
                            try self.errf("E0201", span, "unknown interface '{s}' in `{s}`", .{ base, n.name });
                            return self.t_unknown;
                        }
                    }
                    // RFC-0006/0019: record for on-demand vtable generation (§7.4).
                    try self.prog.dyn_interfaces.put(iface_name, {});
                    if (!self.dyn_checked.contains(iface_name)) {
                        try self.dyn_checked.put(iface_name, {});
                        try self.checkInterfaceDynUsable(iface_name, span);
                    }
                    const dirty = try std.fmt.allocPrint(self.alloc, "dyn {s}", .{iface_name});
                    return self.ctx.add(.{ .named = dirty });
                }
                if (self.prim_map.get(n.name)) |id| {
                    if (n.args.len != 0) {
                        try self.errf("E0201", span, "primitive type '{s}' does not take type arguments", .{n.name});
                    }
                    return id;
                }
                if (std.mem.indexOfScalar(u8, n.name, '.')) |dot| {
                    return self.resolveQualifiedType(n.name[0..dot], n.name[dot + 1 ..], n.args, span);
                }
                if (n.args.len > 0) {
                    if (self.iface_decls.contains(n.name)) {
                        const inst = (try self.instantiateGenericInterface(n.name, n.args, span)) orelse return self.t_unknown;
                        return self.ctx.add(.{ .named = inst });
                    }
                    return self.instantiateGenericAggregate(n.name, n.args, span);
                }
                if (self.isUserTypeName(n.name)) {
                    if (self.isGenericTypeName(n.name)) {
                        try self.errf("E0500", span, "generic type '{s}' requires type arguments; write '{s}<T>'", .{ n.name, n.name });
                        return self.t_unknown;
                    }
                    return self.ctx.add(.{ .named = n.name });
                }
                if (self.prog.error_sets.contains(n.name)) {
                    try self.errf("E0607", span, "error set '{s}' cannot be used as a value type; write '{s}!T' for a fallible return type", .{ n.name, n.name });
                    return self.t_unknown;
                }
                try self.errf("E0201", span, "unknown type '{s}'", .{n.name});
                return self.t_unknown;
            },
            .int_lit => |v| {
                try self.errf("E0202", span, "integer literal {d} is a comptime value generic argument, not a type; it is only valid inside a generic argument list such as `Buf<i32, {d}>`", .{ v, v });
                return self.t_unknown;
            },
            .array_param => |ap| {
                const len = self.lookupComptime(ap.name) orelse {
                    try self.errf("E0201", span, "unknown comptime parameter '{s}' in array length; declare it as `comptime {s}: usize` on the generic function/type", .{ ap.name, ap.name });
                    return self.t_unknown;
                };
                const elem = try self.resolveType(ap.elem, span);
                return self.ctx.add(.{ .array = .{ .len = len, .elem = elem } });
            },
            .slice => |child| return self.ctx.add(.{ .slice = try self.resolveType(child, span) }),
            .many_ptr => |child| return self.ctx.add(.{ .many_ptr = try self.resolveType(child, span) }),
            .array => |a| return self.ctx.add(.{ .array = .{ .len = a.len, .elem = try self.resolveType(a.elem, span) } }),
            .inferred_array => |elem| {
                _ = elem;
                try self.errf("E0202", span, "`[_]T` is only allowed as the type of an array literal; use `[N]T` here", .{});
                return self.t_unknown;
            },
            .optional => |child| return self.ctx.add(.{ .optional = try self.resolveType(child, span) }),
            .error_union => |child| return self.ctx.add(.{ .error_union = try self.resolveType(child, span) }),
            .error_set_union => |x| {
                if (!self.prog.error_sets.contains(x.set)) {
                    try self.errf("E0607", span, "unknown error set '{s}'; declare it with `error {s} {{ ... }}`", .{ x.set, x.set });
                }
                const payload = try self.resolveType(x.payload, span);
                // The type context mirrors the C ABI: `Set!T` and `!T` share the
                // same error-union representation; the concrete set lives in
                // Program.fn_error_sets / Program.error_sets.
                return self.ctx.add(.{ .error_union = payload });
            },
            .ptr => |p| return self.ctx.add(.{ .ptr = .{ .child = try self.resolveType(p.child, span), .mutable = p.mutable } }),
            .raw_ptr => |p| return self.ctx.add(.{ .raw_ptr = .{ .child = try self.resolveType(p.child, span), .mutable = p.mutable } }),
            .func => |f| {
                var params = try self.alloc.alloc(TypeId, f.params.len);
                for (f.params, 0..) |p, i| params[i] = try self.resolveType(p, span);
                const ret = if (f.ret) |r| try self.resolveType(r, span) else self.t_void;
                return self.ctx.add(.{ .func = .{ .params = params, .ret = ret } });
            },
        }
    }

    fn lookupComptime(self: *Checker, name: []const u8) ?u64 {
        if (self.active_comptime) |m| {
            if (m.get(name)) |v| return v;
        }
        return null;
    }

    fn lookupSubst(self: *Checker, name: []const u8) ?TypeId {
        if (self.active_subst) |m| {
            if (m.get(name)) |id| return id;
        }
        if (self.currentFn()) |f| {
            if (f.subst) |m| {
                if (m.get(name)) |id| return id;
            }
        }
        return null;
    }

    fn isUserTypeName(self: *Checker, name: []const u8) bool {
        return self.prog.aggregates.contains(name) or
            self.prog.enums.contains(name) or
            self.prog.interfaces.contains(name) or
            self.iface_decls.contains(name);
    }

    fn errorSetInfo(self: *Checker, name: []const u8) ?*types.ErrorSetInfo {
        return self.prog.error_sets.get(name);
    }

    fn resolveQualifiedType(self: *Checker, alias: []const u8, name: []const u8, args: []const *ast.TypeRef, span: Span) !TypeId {
        const module = self.imports.get(alias) orelse {
            try self.errf("E0201", span, "unknown module alias '{s}'; import it first", .{alias});
            return self.t_unknown;
        };
        try self.checkExternalVisibility(name, span, module);
        if (args.len > 0) {
            if (self.iface_decls.contains(name)) {
                const inst = (try self.instantiateGenericInterface(name, args, span)) orelse return types.unknown_type;
                return self.ctx.add(.{ .named = inst });
            }
            return self.instantiateGenericAggregate(name, args, span);
        }
        if (self.isUserTypeName(name)) {
            if (self.isGenericTypeName(name)) {
                try self.errf("E0500", span, "generic type '{s}' requires type arguments; write '{s}<T>'", .{ name, name });
                return self.t_unknown;
            }
            return self.ctx.add(.{ .named = name });
        }
        try self.errf("E0201", span, "unknown type '{s}.{s}' (module '{s}')", .{ alias, name, module });
        return self.t_unknown;
    }

    fn findAggregateInstantiation(self: *Checker, base_name: []const u8, type_args: []const TypeId) ?*const types.Instantiation {
        if (self.prog.findInstantiation(base_name, type_args)) |inst| {
            if (inst.kind == .aggregate) return inst;
        }
        // Guard against a same-named generic function instantiation shadowing the
        // aggregate entry (separate namespaces can share a name).
        for (self.prog.instantiations.items) |*inst| {
            if (inst.kind != .aggregate) continue;
            if (!std.mem.eql(u8, inst.base_name, base_name)) continue;
            if (inst.type_args.len != type_args.len) continue;
            var same = true;
            for (inst.type_args, type_args) |x, y| {
                if (x != y) {
                    same = false;
                    break;
                }
            }
            if (same) return inst;
        }
        return null;
    }

    fn findInstantiationByMangled(self: *Checker, mangled: []const u8) ?*const types.Instantiation {
        for (self.prog.instantiations.items) |*inst| {
            if (inst.kind == .aggregate and std.mem.eql(u8, inst.mangled, mangled)) return inst;
        }
        return null;
    }

    fn findFuncInstantiationByMangled(self: *Checker, mangled: []const u8) ?*const types.Instantiation {
        for (self.prog.instantiations.items) |*inst| {
            if (inst.kind == .func and std.mem.eql(u8, inst.mangled, mangled)) return inst;
        }
        return null;
    }

    fn genericArgsFromTypeIds(self: *Checker, base_name: []const u8, type_ids: []const TypeId) !GenericArgList {
        const order = try self.alloc.alloc(GenericArg, type_ids.len);
        const names = try self.alloc.alloc([]const u8, type_ids.len);
        for (type_ids, 0..) |t, i| {
            order[i] = .{ .type = t };
            names[i] = self.describe(t);
        }
        return .{
            .order = order,
            .type_ids = type_ids,
            .values = &.{},
            .names = names,
            .mangled = try self.mangleGenericArgs(base_name, order),
        };
    }

    fn comptimeEnvFor(self: *Checker, generics: []const ast.GenericParam, values: []const u64) !std.StringHashMap(u64) {
        var env = std.StringHashMap(u64).init(self.alloc);
        var vi: usize = 0;
        for (generics) |g| {
            if (!g.is_comptime) continue;
            try env.put(g.name, values[vi]);
            vi += 1;
        }
        return env;
    }

    fn genericArgRefs(self: *Checker, order: []const GenericArg, span: Span, owner: []const u8) ![]const *ast.TypeRef {
        var refs = std.ArrayList(*ast.TypeRef).init(self.alloc);
        defer refs.deinit();
        for (order) |a| {
            switch (a) {
                .type => |t| {
                    const r = (try types.typeToRef(self.ctx, self.alloc, t)) orelse {
                        try self.errf("E0500", span, "cannot monomorphize '{s}': type argument '{s}' has no source-level representation", .{ owner, self.describe(t) });
                        return error.ConcreteTypeRefUnavailable;
                    };
                    try refs.append(r);
                },
                .value => |v| {
                    const r = try self.alloc.create(ast.TypeRef);
                    r.* = .{ .int_lit = v };
                    try refs.append(r);
                },
            }
        }
        return try refs.toOwnedSlice();
    }

    fn genericTypeParams(self: *Checker, name: []const u8) ?[]const ast.GenericParam {
        if (self.agg_decls.get(name)) |d| return d.generics;
        if (self.enum_decls.get(name)) |d| return d.generics;
        if (self.iface_decls.get(name)) |d| return d.generics;
        return null;
    }

    fn isGenericTypeName(self: *Checker, name: []const u8) bool {
        const params = self.genericTypeParams(name) orelse return false;
        return params.len > 0;
    }

    /// E0509 with the current monomorphization chain (reported once per unit).
    fn monoDepthExceeded(self: *Checker, span: Span, name: []const u8, mangled: []const u8) !void {
        if (self.depth_limit_reported) return;
        self.depth_limit_reported = true;
        var chain = std.ArrayList(u8).init(self.alloc);
        defer chain.deinit();
        for (self.inst_stack.items, 0..) |m, i| {
            if (i > 0) try chain.appendSlice(" -> ");
            try chain.appendSlice(m);
        }
        if (chain.items.len > 0) try chain.appendSlice(" -> ");
        try chain.appendSlice(mangled);
        try self.errf("E0509", span, "monomorphization depth limit ({d}) exceeded while instantiating '{s}'; instantiation chain: {s}", .{ max_mono_depth, name, chain.items });
    }

    fn checkTypeParamConstraints(self: *Checker, generics: []const ast.GenericParam, type_args: []const TypeId, span: Span, owner: []const u8) !void {
        for (generics, type_args) |g, t| {
            for (g.constraints) |c| {
                const cr = try self.checkConstraintDetailed(t, c);
                if (!cr.ok) try self.reportConstraintFailure(t, c, g.name, owner, span, cr.detail);
            }
        }
    }

    fn comptimeTypeIsUsize(g: ast.GenericParam) bool {
        return g.is_comptime and g.constraints.len == 1 and std.mem.eql(u8, g.constraints[0], "usize");
    }

    fn mangleGenericArgs(self: *Checker, base: []const u8, order: []const GenericArg) ![]const u8 {
        var out = try self.alloc.dupe(u8, base);
        for (order) |a| {
            out = switch (a) {
                .type => |t| try std.fmt.allocPrint(self.alloc, "{s}${s}", .{ out, try self.mangleType(t) }),
                .value => |v| try std.fmt.allocPrint(self.alloc, "{s}${d}", .{ out, v }),
            };
        }
        return out;
    }

    /// Validate generic arguments against the declaration's parameter kinds
    /// (RFC-0015): type parameters take types, `comptime N: usize` parameters
    /// take integer literals. Returns null after reporting an error.
    fn resolveGenericArgs(self: *Checker, base_name: []const u8, generics: []const ast.GenericParam, arg_refs: []const *ast.TypeRef, span: Span) !?GenericArgList {
        if (arg_refs.len != generics.len) {
            try self.errf("E0500", span, "generic target '{s}' expects {d} generic argument(s), found {d}", .{ base_name, generics.len, arg_refs.len });
            return null;
        }
        var order = std.ArrayList(GenericArg).init(self.alloc);
        defer order.deinit();
        var type_ids = std.ArrayList(TypeId).init(self.alloc);
        defer type_ids.deinit();
        var values = std.ArrayList(u64).init(self.alloc);
        defer values.deinit();
        var names = std.ArrayList([]const u8).init(self.alloc);
        defer names.deinit();
        var bad = false;
        for (generics, arg_refs) |g, ref| {
            if (g.is_comptime) {
                if (!comptimeTypeIsUsize(g)) {
                    try self.errf("E0500", span, "comptime parameter '{s}' of '{s}' must be declared as `comptime {s}: usize` (M2 only supports usize value parameters)", .{ g.name, base_name, g.name });
                    bad = true;
                }
                switch (ref.*) {
                    .int_lit => |v| {
                        try order.append(.{ .value = v });
                        try values.append(v);
                        try names.append(try std.fmt.allocPrint(self.alloc, "{d}", .{v}));
                    },
                    .named => |n| {
                        if (n.args.len == 0) {
                            if (self.lookupComptime(n.name)) |v| {
                                // Inside a generic body the value parameter is
                                // already bound (`Buf<T, N>` with N from env).
                                try order.append(.{ .value = v });
                                try values.append(v);
                                try names.append(try std.fmt.allocPrint(self.alloc, "{d}", .{v}));
                            } else if (self.lookupSubst(n.name) != null) {
                                // Generic declaration base signature: the value is
                                // not known yet; defer instantiation silently.
                                return null;
                            } else {
                                try self.errf("E0202", span, "comptime value parameter '{s}' of '{s}' requires an integer literal argument, found a type", .{ g.name, base_name });
                                bad = true;
                                try order.append(.{ .value = 0 });
                                try values.append(0);
                                try names.append("");
                            }
                        } else {
                            try self.errf("E0202", span, "comptime value parameter '{s}' of '{s}' requires an integer literal argument, found a type", .{ g.name, base_name });
                            bad = true;
                            try order.append(.{ .value = 0 });
                            try values.append(0);
                            try names.append("");
                        }
                    },
                    else => {
                        try self.errf("E0202", span, "comptime value parameter '{s}' of '{s}' requires an integer literal argument, found a type", .{ g.name, base_name });
                        bad = true;
                        try order.append(.{ .value = 0 });
                        try values.append(0);
                        try names.append("");
                    },
                }
            } else {
                switch (ref.*) {
                    .int_lit => |v| {
                        try self.errf("E0202", span, "integer literal {d} is a value argument, but generic parameter '{s}' of '{s}' is a type parameter", .{ v, g.name, base_name });
                        bad = true;
                        try order.append(.{ .type = types.unknown_type });
                        try type_ids.append(types.unknown_type);
                        try names.append("");
                    },
                    else => {
                        const id = try self.resolveType(ref, span);
                        try order.append(.{ .type = id });
                        try type_ids.append(id);
                        try names.append(self.describe(id));
                        if (id == types.unknown_type) bad = true;
                    },
                }
            }
        }
        if (bad) return null;
        const mangled = try self.mangleGenericArgs(base_name, order.items);
        return .{
            .order = try order.toOwnedSlice(),
            .type_ids = try type_ids.toOwnedSlice(),
            .values = try values.toOwnedSlice(),
            .names = try names.toOwnedSlice(),
            .mangled = mangled,
        };
    }

    /// Constraints only apply to type parameters; value parameters were already
    /// validated as `usize` during classification.
    fn checkGenericArgConstraints(self: *Checker, generics: []const ast.GenericParam, args: GenericArgList, span: Span, owner: []const u8) !void {
        var ti: usize = 0;
        for (generics) |g| {
            if (g.is_comptime) continue;
            const t = args.type_ids[ti];
            ti += 1;
            for (g.constraints) |c| {
                const cr = try self.checkConstraintDetailed(t, c);
                if (!cr.ok) try self.reportConstraintFailure(t, c, g.name, owner, span, cr.detail);
            }
        }
    }

    fn recordComptimeValues(self: *Checker, mangled: []const u8, values: []const u64) !void {
        if (values.len == 0) return;
        try self.comptime_inst_values.put(mangled, try self.alloc.dupe(u64, values));
    }

    /// Instantiate a generic interface (RFC-0019): clone its method signatures
    /// with the type parameters substituted (Self preserved), register the
    /// instance in Program.interfaces and return its mangled name.
    fn instantiateGenericInterface(self: *Checker, base_name: []const u8, arg_refs: []const *ast.TypeRef, span: Span) !?[]const u8 {
        const decl = self.iface_decls.get(base_name) orelse {
            if (self.prog.interfaces.contains(base_name)) {
                try self.errf("E0500", span, "interface '{s}' is not generic and does not take type arguments", .{base_name});
            } else {
                try self.errf("E0201", span, "unknown interface '{s}'", .{base_name});
            }
            return null;
        };
        if (decl.generics.len == 0) {
            if (arg_refs.len > 0) {
                try self.errf("E0500", span, "interface '{s}' is not generic and does not take type arguments", .{base_name});
                return null;
            }
            return base_name;
        }
        const args = (try self.resolveGenericArgs(base_name, decl.generics, arg_refs, span)) orelse return null;
        const mangled = args.mangled;
        if (self.prog.interfaces.contains(mangled)) return mangled; // dedupe
        try self.checkGenericArgConstraints(decl.generics, args, span, base_name);
        const arg_refs2 = self.genericArgRefs(args.order, span, base_name) catch return null;
        var param_names = std.ArrayList([]const u8).init(self.alloc);
        defer param_names.deinit();
        for (decl.generics) |g| try param_names.append(g.name);
        var env = instantiate.Env.init(self.alloc, param_names.items, arg_refs2);
        var value_env = try self.comptimeEnvFor(decl.generics, args.values);
        defer value_env.deinit();
        const saved_ct = self.active_comptime;
        self.active_comptime = &value_env;
        defer self.active_comptime = saved_ct;

        const info = try self.alloc.create(types.InterfaceInfo);
        info.* = .{ .name = mangled, .methods = std.StringHashMap(*const ast.FnDecl).init(self.alloc), .method_names = &.{} };
        var names = std.ArrayList([]const u8).init(self.alloc);
        defer names.deinit();
        for (decl.methods) |m| {
            if (info.methods.contains(m.name)) {
                try self.errf("E0201", m.span, "duplicate interface method '{s}' in '{s}'", .{ m.name, mangled });
                continue;
            }
            if (m.generics.len > 0) {
                try self.errf("E0500", m.span, "generic interface methods are not supported yet (M2-7)", .{});
                continue;
            }
            // Keep the source method name on the clone: it is used for impl
            // conformance matching and dyn lookup; signatures are built with a
            // per-callsite key separately.
            const mclone = try env.fnDecl(m, m.name);
            try info.methods.put(m.name, mclone);
            try names.append(m.name);
        }
        info.method_names = try names.toOwnedSlice();
        try self.prog.interfaces.put(mangled, info);
        return mangled;
    }

    /// Instantiate a generic struct/class/enum (RFC-0005): clone via
    /// `instantiate.zig`, register Program maps/instantiations, resolve concrete
    /// field/payload types and clone + check methods.
    fn instantiateGenericAggregate(self: *Checker, base_name: []const u8, arg_refs: []const *ast.TypeRef, span: Span) !TypeId {
        const struct_decl = self.agg_decls.get(base_name);
        const enum_decl_ = self.enum_decls.get(base_name);
        if (struct_decl == null and enum_decl_ == null) {
            if (self.prog.aggregates.contains(base_name) or self.prog.enums.contains(base_name)) {
                try self.errf("E0500", span, "type '{s}' is not generic and does not take type arguments", .{base_name});
            } else {
                try self.errf("E0201", span, "unknown generic type '{s}'", .{base_name});
            }
            return types.unknown_type;
        }
        const generics: []const ast.GenericParam = if (struct_decl) |d| d.generics else enum_decl_.?.generics;
        const args = (try self.resolveGenericArgs(base_name, generics, arg_refs, span)) orelse return types.unknown_type;
        if (self.findInstantiationByMangled(args.mangled)) |inst| {
            return self.ctx.add(.{ .named = inst.mangled });
        }
        try self.checkGenericArgConstraints(generics, args, span, base_name);
        if (self.generic_depth >= max_mono_depth) {
            try self.monoDepthExceeded(span, base_name, args.mangled);
            return types.unknown_type;
        }
        if (comptime has_aggregate_clone) {
            return self.instantiateAggregateClone(struct_decl, enum_decl_, base_name, generics, args, span);
        } else {
            try self.errf("E0500", span, "generic aggregate '{s}' instantiation is not supported yet (instantiate.Env aggregate cloning pending)", .{base_name});
            return types.unknown_type;
        }
    }

    fn instantiateAggregateClone(
        self: *Checker,
        struct_decl: ?*const ast.StructDecl,
        enum_decl_: ?*const ast.EnumDecl,
        base_name: []const u8,
        generics: []const ast.GenericParam,
        args: GenericArgList,
        span: Span,
    ) !TypeId {
        const mangled = args.mangled;
        const type_names = args.names;
        // Env arguments in generic-declaration order (types + `.int_lit` values).
        var arg_refs = std.ArrayList(*ast.TypeRef).init(self.alloc);
        defer arg_refs.deinit();
        for (args.order) |a| {
            switch (a) {
                .type => |t| {
                    const r = (try types.typeToRef(self.ctx, self.alloc, t)) orelse {
                        try self.errf("E0500", span, "cannot monomorphize generic type '{s}': type argument '{s}' has no source-level representation", .{ base_name, self.describe(t) });
                        return types.unknown_type;
                    };
                    try arg_refs.append(r);
                },
                .value => |v| {
                    const r = try self.alloc.create(ast.TypeRef);
                    r.* = .{ .int_lit = v };
                    try arg_refs.append(r);
                },
            }
        }
        var param_names = std.ArrayList([]const u8).init(self.alloc);
        defer param_names.deinit();
        for (generics) |g| try param_names.append(g.name);
        var env = instantiate.Env.init(self.alloc, param_names.items, arg_refs.items);
        const inst_ty = try self.ctx.add(.{ .named = mangled });
        // RFC-0015 fallback environment: resolve any `[N]T` left in declarations
        // that were not reached through Env substitution.
        var value_env = std.StringHashMap(u64).init(self.alloc);
        defer value_env.deinit();
        var vi: usize = 0;
        for (generics) |g| {
            if (!g.is_comptime) continue;
            try value_env.put(g.name, args.values[vi]);
            vi += 1;
        }
        const saved_comptime = self.active_comptime;
        self.active_comptime = &value_env;
        defer self.active_comptime = saved_comptime;

        self.generic_depth += 1;
        try self.inst_stack.append(mangled);
        defer {
            _ = self.inst_stack.pop();
            self.generic_depth -= 1;
        }

        if (struct_decl) |sd| {
            const clone = try env.structDecl(sd, mangled);
            const info = try self.alloc.create(types.AggregateInfo);
            info.* = .{
                .name = mangled,
                .kind = clone.kind,
                .fields = &.{},
                .methods = std.StringHashMap(*const ast.FnDecl).init(self.alloc),
                .generics = &.{},
            };
            // Register maps/instantiation before resolving field types: recursive
            // self-referential instances then dedupe instead of recursing forever.
            try self.prog.aggregates.put(mangled, info);
            try self.prog.instantiations.append(.{
                .base_name = base_name,
                .kind = .aggregate,
                .type_args = try self.alloc.dupe(TypeId, args.type_ids),
                .type_names = type_names,
                .mangled = mangled,
                .struct_decl = clone,
            });
            try self.recordComptimeValues(mangled, args.values);
            var fields = try self.alloc.alloc(types.FieldInfo, clone.fields.len);
            for (clone.fields, 0..) |fd, i| {
                const fty = try self.resolveType(fd.ty, fd.span);
                fields[i] = .{ .name = fd.name, .ty = fty, .public = fd.visibility == .public };
            }
            info.fields = fields;

            // Pass 1: clone + register all methods first so methods can call each
            // other regardless of declaration order.
            var clones = std.ArrayList(*const ast.FnDecl).init(self.alloc);
            defer clones.deinit();
            for (sd.methods) |md| {
                if (info.methods.contains(md.name)) {
                    try self.errf("E0201", md.span, "duplicate method '{s}' in type '{s}'", .{ md.name, mangled });
                    continue;
                }
                if (md.generics.len > 0) {
                    // RFC-0007: generic methods are instantiated per call; the
                    // aggregate instance supplies the T substitution.
                    const ctx_key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ mangled, md.name });
                    try self.generic_methods.put(ctx_key, .{
                        .decl = md,
                        .agg_ty = inst_ty,
                        .agg_mangled = mangled,
                        .agg_generics = sd.generics,
                        .agg_args = args.type_ids,
                        .agg_values = args.values,
                    });
                    try info.methods.put(md.name, md);
                    continue;
                }
                const key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ mangled, md.name });
                const mclone = try env.fnDecl(md, key);
                try info.methods.put(md.name, mclone);
                try clones.append(mclone);
            }
            // Pass 2: signatures.
            for (clones.items) |mclone| {
                const sig = try self.buildFnSigFor(mclone, mclone.name, inst_ty, null, &.{});
                try self.prog.fn_sigs.put(mclone.name, sig);
            }
            // Pass 3: bodies are deferred to checkBodies so every top-level
            // declaration of every merged module is collected first.
            for (clones.items) |mclone| {
                try self.pending_agg_bodies.append(.{ .decl = mclone, .self_type = inst_ty });
            }
            return inst_ty;
        }

        // Generic enum: Instantiation has no enum slot (frozen contract), so the
        // clone is registered through Program.enums (and struct_decl = null);
        // codegen can emit the C enum from EnumInfo.
        const eclone = try env.enumDecl(enum_decl_.?, mangled);
        const info = try self.alloc.create(types.EnumInfo);
        info.* = .{ .name = mangled, .variants = &.{} };
        try self.prog.enums.put(mangled, info);
        try self.prog.instantiations.append(.{
            .base_name = base_name,
            .kind = .aggregate,
            .type_args = try self.alloc.dupe(TypeId, args.type_ids),
            .type_names = type_names,
            .mangled = mangled,
            .struct_decl = null,
        });
        try self.recordComptimeValues(mangled, args.values);
        var variants = try self.alloc.alloc(types.VariantInfo, eclone.variants.len);
        for (eclone.variants, 0..) |v, i| {
            const payload = if (v.payload) |p| try self.resolveType(p, v.span) else null;
            variants[i] = .{ .name = v.name, .payload = payload, .tag = @intCast(i) };
        }
        info.variants = variants;
        return inst_ty;
    }

    /// Signature key for a method: already-qualified clone names (e.g.
    /// "Box$i32.get") are used verbatim; ordinary declarations get "Type.method".
    fn methodKey(self: *Checker, agg_name: []const u8, mdecl: *const ast.FnDecl) ![]const u8 {
        if (mdecl.name.len > agg_name.len and std.mem.startsWith(u8, mdecl.name, agg_name) and mdecl.name[agg_name.len] == '.') {
            return mdecl.name;
        }
        return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ agg_name, mdecl.name });
    }

    fn mangleName(self: *Checker, base: []const u8, args: []const TypeId) ![]const u8 {
        var out = try self.alloc.dupe(u8, base);
        for (args) |a| {
            out = try std.fmt.allocPrint(self.alloc, "{s}${s}", .{ out, try self.mangleType(a) });
        }
        return out;
    }

    fn mangleType(self: *Checker, id: TypeId) ![]const u8 {
        const t = self.ctx.get(id);
        return switch (t) {
            .unknown => "unknown",
            .void => "void",
            .bool_ => "bool",
            .char_ => "char",
            .int => |i| try self.alloc.dupe(u8, i.name()),
            .float => |f| if (f.bits == 32) "f32" else "f64",
            .str => "str",
            .slice => |e| std.fmt.allocPrint(self.alloc, "slice_{s}", .{try self.mangleType(e)}),
            .many_ptr => |e| std.fmt.allocPrint(self.alloc, "mptr_{s}", .{try self.mangleType(e)}),
            .array => |a| std.fmt.allocPrint(self.alloc, "arr{d}_{s}", .{ a.len, try self.mangleType(a.elem) }),
            .optional => |e| std.fmt.allocPrint(self.alloc, "opt_{s}", .{try self.mangleType(e)}),
            .error_union => |e| std.fmt.allocPrint(self.alloc, "err_{s}", .{try self.mangleType(e)}),
            .ptr => |p| std.fmt.allocPrint(self.alloc, "{s}{s}", .{ if (p.mutable) "mutref_" else "ref_", try self.mangleType(p.child) }),
            .raw_ptr => |p| std.fmt.allocPrint(self.alloc, "{s}{s}", .{ if (p.mutable) "mutptr_" else "ptr_", try self.mangleType(p.child) }),
            .named => |n| n,
            .func => "fn",
            .comptime_int => "comptime_int",
            .comptime_float => "comptime_float",
            .null_type => "null",
        };
    }

    // -- visibility ---------------------------------------------------------

    fn checkExternalVisibility(self: *Checker, name: []const u8, span: Span, module: []const u8) !void {
        const vis = self.visibility.get(name) orelse return;
        if (vis == .private) {
            try self.errf("E0205", span, "'{s}' is private in module '{s}'; declare it with `pub` to use it from another module", .{ name, module });
        }
    }

    // -- coercion -----------------------------------------------------------

    fn expectValue(self: *Checker, e: ?*const ast.Expr, actual: TypeId, expected: TypeId, span: Span) !TypeId {
        if (expected == types.unknown_type or actual == types.unknown_type) return actual;
        // An integer constant that does not fit the annotated type would be
        // silently narrowed by the C backend, so reject it here (E0202). When
        // that fires for two integer types the value diagnostic below already
        // says everything, so the generic "expected .. found .." is skipped.
        var int_const_reported = false;
        if (e) |ex| int_const_reported = try self.checkIntConstFits(ex, expected);
        if (actual == expected) return actual;
        if (int_const_reported and tagOf(self.ctx.get(actual)) == .int and tagOf(self.ctx.get(expected)) == .int) return actual;
        // RFC-0009 E0714: `scope { ... }` has type void and cannot be used as a value.
        if (e) |ex| {
            if (isScopeExpr(ex) and !self.isVoidLike(expected)) {
                try self.errf("E0714", span, "`scope {{ ... }}` has type 'void' in M2-9a and cannot be used as a value; use it as a statement", .{});
                return actual;
            }
        }
        if (self.isErrorType(actual)) {
            const et = self.ctx.get(expected);
            if (tagOf(et) == .error_union) return actual;
        }
        const at = self.ctx.get(actual);
        const et = self.ctx.get(expected);
        if (tagOf(at) == .error_union) {
            if (self.in_try_block > 0) {
                if (e) |ex| try self.checkErrorPropagation(ex, span, "implicit propagation inside a block-level `try`");
                return self.expectValue(e, at.error_union, expected, span);
            }
            if (e != null and self.isErrorValueExpr(e.?)) return actual;
            try self.errf("E0601", span, "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(actual)});
            return actual;
        }
        if (tagOf(et) == .error_union) {
            return self.expectValue(e, actual, et.error_union, span);
        }
        if (tagOf(et) == .optional) {
            if (tagOf(at) == .null_type) return expected;
            if (tagOf(at) == .optional) {
                if (self.expectValueInner(at.optional, et.optional)) return expected;
                try self.errf("E0202", span, "expected '{s}', found '{s}'", .{ self.describe(expected), self.describe(actual) });
                return actual;
            }
            if (self.expectValueInner(actual, et.optional)) return expected;
            if (self.dynInterfaceOf(et.optional) != null) {
                _ = try self.expectValue(e, actual, et.optional, span);
                return expected;
            }
            try self.errf("E0202", span, "expected '{s}', found '{s}'", .{ self.describe(expected), self.describe(actual) });
            return actual;
        }
        if (tagOf(at) == .null_type) {
            try self.errf("E0401", span, "expected '{s}', found `null`; `null` is only valid where an optional '?T' is expected", .{self.describe(expected)});
            return actual;
        }
        if (tagOf(at) == .optional) {
            try self.errf("E0401", span, "expected '{s}', found '{s}'; handle the optional with `if (x) |v|`, `x orelse default`, or `x.?`", .{ self.describe(expected), self.describe(actual) });
            return actual;
        }
        // §4.1.4 implicit pointer conversions (Zig-like):
        //   &T -> *T, &mut T -> *mut T (unsafe only), *mut T -> *T;
        //   *T -> *mut T and *T -> &T are rejected.
        if (tagOf(et) == .raw_ptr and tagOf(at) == .ptr) {
            try self.requireUnsafeForExpr(e, span, "implicit reference-to-raw-pointer conversion");
            if (at.ptr.child != et.raw_ptr.child) {
                try self.errf("E0202", span, "expected '{s}', found '{s}'; pointer target types differ", .{ self.describe(expected), self.describe(actual) });
                return actual;
            }
            if (at.ptr.mutable or !et.raw_ptr.mutable) return expected;
            try self.errf("E0202", span, "cannot implicitly convert '{s}' to '{s}': a shared reference cannot become a mutable raw pointer; use `&mut` or an explicit cast inside `unsafe`", .{ self.describe(actual), self.describe(expected) });
            return actual;
        }
        if (tagOf(et) == .raw_ptr and tagOf(at) == .raw_ptr) {
            if (at.raw_ptr.child != et.raw_ptr.child) {
                try self.errf("E0202", span, "expected '{s}', found '{s}'; pointer target types differ", .{ self.describe(expected), self.describe(actual) });
                return actual;
            }
            if (!et.raw_ptr.mutable) return expected; // *mut T -> *T (and *T -> *T is identity)
            if (!at.raw_ptr.mutable) {
                try self.errf("E0202", span, "cannot implicitly convert read-only raw pointer '{s}' to mutable '{s}'; keep the source as `*mut T`", .{ self.describe(actual), self.describe(expected) });
                return actual;
            }
            return expected;
        }
        if (tagOf(at) == .raw_ptr and tagOf(et) == .ptr) {
            try self.errf("E0202", span, "raw pointer '{s}' does not implicitly convert to reference '{s}'; dereference it in an `unsafe` context (or use an explicit cast)", .{ self.describe(actual), self.describe(expected) });
            return actual;
        }
        // RFC-0006 coercion into `dyn Interface`.
        if (self.dynInterfaceOf(expected)) |iface| {
            return self.coerceToDyn(actual, expected, iface, span);
        }
        if (self.dynInterfaceOf(actual)) |_| {
            try self.errf("E0202", span, "cannot convert '{s}' to '{s}'; `dyn` values cannot be downcast in M2-5 (no implicit unwrapping/downcast)", .{ self.describe(actual), self.describe(expected) });
            return actual;
        }
        if (self.typesCompatible(actual, expected)) return expected;
        const an = self.numericTag(actual);
        const en = self.numericTag(expected);
        if (an != null and en != null) {
            try self.errf("E0202", span, "expected '{s}', found '{s}'; numeric types do not convert implicitly, use an explicit `as` cast", .{ self.describe(expected), self.describe(actual) });
            return actual;
        }
        try self.errf("E0202", span, "expected '{s}', found '{s}'", .{ self.describe(expected), self.describe(actual) });
        return actual;
    }

    fn expectValueInner(self: *Checker, actual: TypeId, expected: TypeId) bool {
        return self.typesCompatible(actual, expected) or actual == types.unknown_type;
    }

    /// E0202: an integer *constant* (literal or constant-folded expression) whose
    /// value does not fit the annotated integer type. Without this the backend
    /// emits `int32_t y = 5000000000;` and C narrows it silently (705032704).
    ///
    /// Deliberately conservative: it only fires when the value is a compile-time
    /// constant (`ctTryConstValue` folds literals, unary `-`, `+ - * / %` over
    /// constants, previously checked module-level scalar `const`s and comptime
    /// blocks — an explicit `as` cast and every runtime value return `null`), and
    /// only when the expected type is a concrete integer type. So
    /// `let y = 5000000000;` (inferred) and `let y: i32 = 5000000000 as i32;`
    /// (explicit truncation) stay legal.
    /// Returns true when it reported, so `expectValue` can skip the generic
    /// "expected 'i32', found 'i64'" duplicate for the same mistake.
    fn checkIntConstFits(self: *Checker, e: *const ast.Expr, expected: TypeId) !bool {
        const exp = self.valueExpected(expected) orelse return false;
        const et = self.ctx.get(exp);
        if (tagOf(et) != .int) return false;
        const cv = self.ctTryConstValue(e) orelse return false;
        if (cv != .int) return false;
        const v = cv.int;
        if (self.ctIntFits(exp, v)) return false;
        const bits: u32 = et.int.bits;
        if (bits == 0 or bits >= 128) return false; // unknown width: stay silent
        const lo: i128 = if (et.int.signed) -(@as(i128, 1) << @intCast(bits - 1)) else 0;
        const hi: i128 = if (et.int.signed) (@as(i128, 1) << @intCast(bits - 1)) - 1 else (@as(i128, 1) << @intCast(bits)) - 1;
        try self.errf("E0202", ast.exprSpan(e), "integer value {d} does not fit in type '{s}' (range {d}..{d}); use an explicit `as` cast or a wider type", .{ v, self.describe(exp), lo, hi });
        return true;
    }

    /// Unannotated integer inference ladder (M3): the smallest type that holds
    /// the value — `i32`, else `i64`, else `u64`; `null` when nothing fits.
    fn intInferTyFor(self: *Checker, v: i128) ?TypeId {
        if (self.ctIntFits(self.t_i32, v)) return self.t_i32;
        if (self.ctIntFits(self.t_i64, v)) return self.t_i64;
        if (self.ctIntFits(self.t_u64, v)) return self.t_u64;
        return null;
    }

    /// Binding type of an unannotated `let`/`var` whose initializer checked as
    /// `comptime_int`: this is where a literal value meets a type nobody wrote,
    /// so fold the value and pick the smallest integer type that holds it
    /// (`let y = 5000000000;` is `i64`, `let s = 42;` stays `i32`).
    ///
    /// A `comptime_int` with no foldable value (a block tail, an unfolded
    /// expression) keeps the historical `i32` default: there is no value to
    /// compare against, and widening it blindly would reject programs that
    /// mix the binding with `i32` values.
    fn inferIntBinding(self: *Checker, init: *const ast.Expr, span: Span, name: []const u8, kind: []const u8) !TypeId {
        const cv = self.ctTryInferValue(init) orelse return self.t_i32;
        if (cv != .int) return self.t_i32;
        return self.inferIntTyForValue(cv.int, span, try std.fmt.allocPrint(self.alloc, "{s} '{s}'", .{ kind, name }));
    }

    /// Shared tail of the ladder: map a folded integer value to `i32`/`i64`/
    /// `u64`, or report E0202 when no inferred type can hold it. `subject` names
    /// the declaration in the diagnostic ("binding 'x'" / "const 'N'").
    fn inferIntTyForValue(self: *Checker, v: i128, span: Span, subject: []const u8) !TypeId {
        if (self.intInferTyFor(v)) |t| return t;
        try self.errf("E0202", span, "integer value {d} does not fit in any inferred type ('i32', 'i64', 'u64'); annotate {s} explicitly or use a smaller value", .{ v, subject });
        return types.unknown_type;
    }

    // -- coercing expression helpers ---------------------------------------

    fn checkExprExpected(self: *Checker, e: *ast.Expr, expected: TypeId) !TypeId {
        const ty = try self.checkExpr(e, expected);
        return self.expectValue(e, ty, expected, ast.exprSpan(e));
    }

    // -- ownership helpers --------------------------------------------------

    fn rootSymbolOf(self: *Checker, e: *ast.Expr) ?*Symbol {
        return switch (e.*) {
            .ident => |x| self.lookupSymbol(x.name),
            .self_ref => self.lookupSymbol("self"),
            .field => |x| self.rootSymbolOf(x.obj),
            .index => |x| self.rootSymbolOf(x.obj),
            .slice_expr => |x| self.rootSymbolOf(x.obj),
            .unwrap => |x| self.rootSymbolOf(x.operand),
            else => null,
        };
    }

    fn activeMutBorrow(self: *Checker, sym: *Symbol) bool {
        return sym.block_mut_borrow or (sym.stmt_serial == self.stmt_serial and sym.stmt_mut_borrow);
    }

    fn activeSharedBorrow(self: *Checker, sym: *Symbol) bool {
        return sym.block_shared_borrow or (sym.stmt_serial == self.stmt_serial and sym.stmt_shared_borrow);
    }

    fn activeAnyBorrow(self: *Checker, sym: *Symbol) bool {
        return self.activeMutBorrow(sym) or self.activeSharedBorrow(sym);
    }

    fn recordBorrow(self: *Checker, sym: *Symbol, mutable: bool, span: Span, escape: bool) !void {
        if (mutable) {
            if (self.activeMutBorrow(sym)) {
                try self.errf("E0303", span, "cannot borrow '{s}' as mutable: it is already mutably borrowed", .{sym.name});
                if (sym.mut_borrow_span) |bs| try self.diags.noteHere(bs, "first mutable borrow is here", .{});
                return;
            }
            if (self.activeSharedBorrow(sym)) {
                try self.errf("E0303", span, "cannot borrow '{s}' as mutable while it is also borrowed as shared", .{sym.name});
                if (sym.shared_borrow_span) |bs| try self.diags.noteHere(bs, "shared borrow is here", .{});
                return;
            }
            if (sym.mut_borrow_span == null) sym.mut_borrow_span = span;
            if (escape) sym.block_mut_borrow = true else {
                sym.stmt_serial = self.stmt_serial;
                sym.stmt_mut_borrow = true;
            }
        } else {
            if (self.activeMutBorrow(sym)) {
                try self.errf("E0303", span, "cannot borrow '{s}' as shared while it is mutably borrowed", .{sym.name});
                if (sym.mut_borrow_span) |bs| try self.diags.noteHere(bs, "mutable borrow is here", .{});
                return;
            }
            if (sym.shared_borrow_span == null) sym.shared_borrow_span = span;
            if (escape) sym.block_shared_borrow = true else {
                sym.stmt_serial = self.stmt_serial;
                sym.stmt_shared_borrow = true;
            }
        }
    }

    fn reportBorrowConflict(self: *Checker, sym: *Symbol, span: Span, action: []const u8) !void {
        if (sym.borrow_report_serial == self.stmt_serial) return;
        sym.borrow_report_serial = self.stmt_serial;
        try self.errf("E0303", span, "cannot {s} '{s}' while it is borrowed", .{ action, sym.name });
        if (sym.mut_borrow_span) |bs| {
            try self.diags.noteHere(bs, "borrow is here", .{});
        } else if (sym.shared_borrow_span) |bs| {
            try self.diags.noteHere(bs, "borrow is here", .{});
        }
    }

    fn checkNoBorrowForMutation(self: *Checker, sym: *Symbol, action: []const u8, span: Span) !void {
        if (self.activeAnyBorrow(sym)) try self.reportBorrowConflict(sym, span, action);
    }

    fn recordedMoveSpan(self: *Checker, sym: *Symbol) Span {
        _ = self;
        return sym.move_span;
    }

    fn moveRoot(self: *Checker, e: *ast.Expr, span: Span) !void {
        const sym = self.rootSymbolOf(e) orelse return;
        if (self.activeAnyBorrow(sym)) try self.reportBorrowConflict(sym, span, "move");
        sym.moved = true;
        sym.move_span = span;
    }

    fn consumeValue(self: *Checker, e: *ast.Expr, ty: TypeId, span: Span) !void {
        if (self.isCopyType(ty)) return;
        try self.moveRoot(e, span);
    }

    fn useSymbol(self: *Checker, sym: *Symbol, span: Span, as_lvalue: bool) !void {
        if (sym.moved and !as_lvalue) {
            try self.errf("E0302", span, "use of moved value '{s}'", .{sym.name});
            try self.diags.noteHere(sym.move_span, "value was moved here", .{});
        }
        if (self.activeMutBorrow(sym) and !as_lvalue) try self.reportBorrowConflict(sym, span, "use");
    }

    // -- lvalue analysis ----------------------------------------------------

    fn analyzeLValue(self: *Checker, e: *ast.Expr) !LValue {
        switch (e.*) {
            .ident => |x| {
                const sym = self.lookupSymbol(x.name) orelse {
                    try self.errf("E0201", spanOfExpr(e), "undefined symbol '{s}'", .{x.name});
                    return .{ .ty = types.unknown_type, .mutable = false, .root = null, .valid = false, .checked = true };
                };
                try self.useSymbol(sym, x.span, true);
                return .{ .ty = sym.ty, .mutable = sym.mutable, .root = sym, .valid = true, .checked = true };
            },
            .self_ref => {
                const sym = self.lookupSymbol("self") orelse {
                    try self.errf("E0201", spanOfExpr(e), "'self' used outside a method", .{});
                    return .{ .ty = types.unknown_type, .mutable = false, .root = null, .valid = false, .checked = true };
                };
                const ty = sym.ty;
                const mutable = if (self.pointerMutability(ty)) |m| m else sym.mutable;
                return .{ .ty = ty, .mutable = mutable, .root = sym, .valid = true, .checked = true };
            },
            .field => |x| {
                const base = try self.analyzeLValue(x.obj);
                var base_ty = base.ty;
                var mutable = base.mutable;
                if (self.pointerMutability(base_ty)) |m| {
                    mutable = m;
                    base_ty = derefChild(self.ctx.get(base_ty)) orelse base_ty;
                }
                if (!base.valid) mutable = false;
                const ft = self.fieldTypeOf(base_ty, x.name) orelse {
                    if (self.aggregateNameOf(base_ty) != null) {
                        if (self.findMethodDecl(base_ty, x.name) != null) {
                            try self.errf("E0301", x.span, "cannot assign to method '{s}'; methods are not assignable", .{x.name});
                        } else {
                            try self.errf("E0203", x.span, "no field '{s}' on type '{s}'", .{ x.name, self.describe(base_ty) });
                        }
                    } else {
                        try self.errf("E0203", x.span, "type '{s}' has no field '{s}'", .{ self.describe(base_ty), x.name });
                    }
                    return .{ .ty = types.unknown_type, .mutable = false, .root = base.root, .valid = false, .checked = true };
                };
                return .{ .ty = ft, .mutable = mutable, .root = base.root, .valid = base.valid, .checked = true };
            },
            .index => |x| {
                const base = try self.analyzeLValue(x.obj);
                var mutable = base.mutable;
                if (self.pointerMutability(base.ty)) |m| mutable = m;
                const elem = self.elementTypeOf(base.ty) orelse {
                    try self.errf("E0202", x.span, "cannot index a value of type '{s}'", .{self.describe(base.ty)});
                    return .{ .ty = types.unknown_type, .mutable = false, .root = base.root, .valid = false, .checked = true };
                };
                _ = try self.checkExprExpected(x.index, self.t_usize);
                return .{ .ty = elem, .mutable = mutable, .root = base.root, .valid = base.valid, .checked = true };
            },
            .slice_expr => |x| {
                const base = try self.analyzeLValue(x.obj);
                var base_ty = base.ty;
                var mutable = base.mutable;
                if (self.pointerMutability(base_ty)) |m| {
                    mutable = m;
                    base_ty = derefChild(self.ctx.get(base_ty)) orelse base_ty;
                }
                if (x.start) |st2| _ = try self.checkExprExpected(st2, self.t_usize);
                if (x.end) |en2| _ = try self.checkExprExpected(en2, self.t_usize);
                switch (self.ctx.get(base_ty)) {
                    .array => |a| return .{ .ty = try self.ctx.add(.{ .slice = a.elem }), .mutable = mutable, .root = base.root, .valid = base.valid, .checked = true },
                    .slice => return .{ .ty = base_ty, .mutable = mutable, .root = base.root, .valid = base.valid, .checked = true },
                    .str => return .{ .ty = self.t_str, .mutable = false, .root = base.root, .valid = base.valid, .checked = true },
                    .many_ptr => |elem| {
                        _ = try self.requireUnsafe(x.span, "slicing a many-item pointer");
                        return .{ .ty = try self.ctx.add(.{ .slice = elem }), .mutable = mutable, .root = base.root, .valid = base.valid, .checked = true };
                    },
                    else => {
                        try self.errf("E0202", x.span, "cannot slice a value of type '{s}'", .{self.describe(base_ty)});
                        return .{ .ty = types.unknown_type, .mutable = false, .root = base.root, .valid = false, .checked = true };
                    },
                }
            },
            .unwrap => |x| {
                const base = try self.analyzeLValue(x.operand);
                const inner = self.optionalInner(base.ty) orelse {
                    try self.errf("E0402", x.span, "cannot unwrap non-optional type '{s}' with `.?`", .{self.describe(base.ty)});
                    return .{ .ty = types.unknown_type, .mutable = false, .root = base.root, .valid = false, .checked = true };
                };
                return .{ .ty = inner, .mutable = base.mutable, .root = base.root, .valid = base.valid, .checked = true };
            },
            .unary => |u| {
                // `*p = v` write-through (Expr.unary{.deref}). Raw/many-item
                // pointer dereference is only legal in an unsafe context.
                if (u.op == .deref) {
                    const ptr_ty = try self.checkExpr(u.operand, null);
                    const t = self.ctx.get(ptr_ty);
                    return switch (t) {
                        .ptr => |p| .{ .ty = p.child, .mutable = p.mutable, .root = self.rootSymbolOf(u.operand), .valid = true, .checked = true },
                        .raw_ptr => |p| blk: {
                            _ = try self.requireUnsafe(u.span, "dereferencing a raw pointer");
                            if (!p.mutable) {
                                try self.errf("E0202", u.span, "cannot write through read-only raw pointer '{s}'; use `*mut T` (and an `unsafe` context)", .{self.describe(ptr_ty)});
                                break :blk .{ .ty = p.child, .mutable = false, .root = null, .valid = false, .checked = true };
                            }
                            break :blk .{ .ty = p.child, .mutable = true, .root = null, .valid = true, .checked = true };
                        },
                        .many_ptr => |c| blk: {
                            _ = try self.requireUnsafe(u.span, "dereferencing a many-item pointer");
                            break :blk .{ .ty = c, .mutable = true, .root = null, .valid = true, .checked = true };
                        },
                        else => blk: {
                            try self.errf("E0202", u.span, "cannot dereference a value of type '{s}'", .{self.describe(ptr_ty)});
                            break :blk .{ .ty = types.unknown_type, .mutable = false, .root = null, .valid = false, .checked = true };
                        },
                    };
                }
                const ty = try self.checkExpr(e, null);
                try self.errf("E0301", spanOfExpr(e), "invalid assignment target; expected a variable, field, or index expression", .{});
                return .{ .ty = ty, .mutable = false, .root = null, .valid = false, .checked = true };
            },
            else => {
                const ty = try self.checkExpr(e, null);
                try self.errf("E0301", spanOfExpr(e), "invalid assignment target; expected a variable, field, or index expression", .{});
                return .{ .ty = ty, .mutable = false, .root = null, .valid = false, .checked = true };
            },
        }
    }

    fn optionalInner(self: *Checker, ty: TypeId) ?TypeId {
        const t = self.ctx.get(ty);
        if (tagOf(t) == .optional) return t.optional;
        return null;
    }

    fn errorInner(self: *Checker, ty: TypeId) ?TypeId {
        const t = self.ctx.get(ty);
        if (tagOf(t) == .error_union) return t.error_union;
        return null;
    }

    fn elementTypeOf(self: *Checker, ty: TypeId) ?TypeId {
        const t = self.ctx.get(ty);
        return switch (t) {
            .slice => |e| e,
            .array => |a| a.elem,
            .many_ptr => |e| e,
            .str => self.t_u8,
            else => null,
        };
    }

    // =======================================================================
    // Phase 1/2: declaration collection & Program fill
    // =======================================================================

    fn run(self: *Checker, file: *ast.File) !void {
        self.file = file;
        try self.collectImports(file);
        try self.predeclare(file);
        try self.collectErrorSets(file);
        try self.collectFns(file);
        try self.fillTypes(file);
        try self.collectConsts(file);
        try self.checkConsts();
        try self.checkBodies(file);
    }

    fn collectImports(self: *Checker, file: *ast.File) !void {
        for (file.imports) |imp| {
            const alias = imp.alias orelse lastSegment(imp.module);
            if (self.imports.get(alias)) |existing| {
                if (!std.mem.eql(u8, existing, imp.module)) {
                    try self.errf("E0201", imp.span, "import alias '{s}' already refers to '{s}'", .{ alias, existing });
                }
                continue;
            }
            try self.imports.put(alias, imp.module);
        }
    }

    fn collectErrorSets(self: *Checker, file: *ast.File) !void {
        for (file.items) |item| switch (item) {
            .error_set_decl => |decl| {
                if (self.prog.error_sets.contains(decl.name) or self.isUserTypeName(decl.name) or self.fn_decls.contains(decl.name)) {
                    try self.errf("E0607", decl.span, "duplicate error set name '{s}'; error set, type and function names must be unique", .{decl.name});
                    continue;
                }
                try self.visibility.put(decl.name, decl.visibility);
                try self.error_set_decls.put(decl.name, decl);
                var variants = std.ArrayList(types.ErrorVariantInfo).init(self.alloc);
                for (decl.variants) |v| {
                    var duplicate = false;
                    for (variants.items) |existing| {
                        if (std.mem.eql(u8, existing.name, v.name)) {
                            try self.errf("E0607", v.span, "duplicate error variant '{s}' in error set '{s}'", .{ v.name, decl.name });
                            duplicate = true;
                            break;
                        }
                    }
                    if (duplicate) continue;
                    // M2 simplification: variant names are globally registered to
                    // one error code, so different error sets MAY declare the same
                    // variant (synonymous errors share the code). E0607 is now only
                    // reported for duplicates inside a single set.
                    const code = try self.registerError(v.name);
                    // RFC-0003 M3-11: resolve the optional variant payload type.
                    var payload_ty: ?TypeId = null;
                    if (v.payload) |pref| {
                        const pt = try self.resolveType(pref, v.span);
                        if (pt != types.unknown_type) {
                            if (try self.checkErrorPayloadType(pt, v.span)) payload_ty = pt;
                        }
                    }
                    try variants.append(.{ .name = v.name, .code = code, .payload = payload_ty });
                }
                const info = try self.alloc.create(types.ErrorSetInfo);
                info.* = .{ .name = decl.name, .variants = try variants.toOwnedSlice() };
                try self.prog.error_sets.put(decl.name, info);
            },
            else => {},
        };
    }

    fn predeclare(self: *Checker, file: *ast.File) !void {
        for (file.items) |item| switch (item) {
            .struct_decl => |decl| {
                if (self.isUserTypeName(decl.name)) {
                    try self.errf("E0201", decl.span, "duplicate type definition '{s}'", .{decl.name});
                    continue;
                }
                try self.visibility.put(decl.name, decl.visibility);
                const info = try self.alloc.create(types.AggregateInfo);
                info.* = .{
                    .name = decl.name,
                    .kind = decl.kind,
                    .fields = &.{},
                    .methods = std.StringHashMap(*const ast.FnDecl).init(self.alloc),
                    .generics = decl.generics,
                };
                try self.prog.aggregates.put(decl.name, info);
                try self.agg_decls.put(decl.name, decl);
                if (decl.is_shared) try self.shared_agg_names.put(decl.name, {});
            },
            .enum_decl => |decl| {
                if (self.isUserTypeName(decl.name)) {
                    try self.errf("E0201", decl.span, "duplicate type definition '{s}'", .{decl.name});
                    continue;
                }
                try self.visibility.put(decl.name, decl.visibility);
                const info = try self.alloc.create(types.EnumInfo);
                info.* = .{ .name = decl.name, .variants = &.{} };
                try self.prog.enums.put(decl.name, info);
                try self.enum_decls.put(decl.name, decl);
            },
            .interface_decl => |decl| {
                if (self.isUserTypeName(decl.name)) {
                    try self.errf("E0201", decl.span, "duplicate type definition '{s}'", .{decl.name});
                    continue;
                }
                try self.visibility.put(decl.name, decl.visibility);
                // RFC-0019: generic interfaces are instantiated on demand; only
                // concrete instances are registered in Program.interfaces.
                if (decl.generics.len == 0) {
                    const info = try self.alloc.create(types.InterfaceInfo);
                    info.* = .{ .name = decl.name, .methods = std.StringHashMap(*const ast.FnDecl).init(self.alloc) };
                    try self.prog.interfaces.put(decl.name, info);
                }
                try self.iface_decls.put(decl.name, decl);
            },
            .impl_decl => |decl| try self.impl_decls.append(decl),
            else => {},
        };
    }

    fn collectFns(self: *Checker, file: *ast.File) !void {
        for (file.items) |item| switch (item) {
            .fn_decl => |decl| {
                if (self.prog.error_sets.contains(decl.name)) {
                    try self.errf("E0607", decl.span, "function '{s}' clashes with an error set name; error set, type and function names must be unique", .{decl.name});
                }
                if (self.fn_decls.contains(decl.name)) {
                    try self.errf("E0201", decl.span, "duplicate function definition '{s}'", .{decl.name});
                    continue;
                }
                try self.visibility.put(decl.name, decl.visibility);
                try self.fn_decls.put(decl.name, decl);
                if (decl.generics.len > 0) {
                    try self.generic_fns.put(decl.name, decl);
                    // Base signature uses <unknown> for generic parameters; real
                    // signatures are registered per instantiation under mangled
                    // names. Functions with comptime value parameters cannot form a
                    // base signature (`Buf<T, N>` needs a concrete N), so they only
                    // get signatures per explicit instantiation.
                    var has_comptime = false;
                    for (decl.generics) |g| {
                        if (g.is_comptime) has_comptime = true;
                    }
                    if (!has_comptime) {
                        var subst = std.StringHashMap(TypeId).init(self.alloc);
                        defer subst.deinit();
                        for (decl.generics) |g| try subst.put(g.name, types.unknown_type);
                        var names = try self.alloc.alloc([]const u8, decl.generics.len);
                        for (decl.generics, 0..) |g, i| names[i] = g.name;
                        const sig = try self.buildFnSigFor(decl, decl.name, null, &subst, names);
                        try self.prog.fn_sigs.put(decl.name, sig);
                    }
                } else {
                    const sig = try self.buildFnSigFor(decl, decl.name, null, null, &.{});
                    try self.prog.fn_sigs.put(decl.name, sig);
                }
                if (decl.hasAttr("test")) try self.prog.tests.append(decl);
                if (std.mem.eql(u8, decl.name, "main")) {
                    if (self.prog.main_fn != null) {
                        try self.errf("E0201", decl.span, "duplicate `main` function", .{});
                    } else {
                        self.prog.main_fn = decl;
                    }
                }
            },
            else => {},
        };
    }

    fn fillTypes(self: *Checker, file: *ast.File) !void {
        for (file.items) |item| switch (item) {
            .struct_decl => |decl| try self.fillAggregate(decl),
            .enum_decl => |decl| try self.fillEnum(decl),
            .interface_decl => |decl| try self.fillInterface(decl),
            .impl_decl => |decl| try self.fillImpl(decl),
            else => {},
        };
    }

    fn fillAggregate(self: *Checker, decl: *const ast.StructDecl) !void {
        const info = self.prog.aggregates.get(decl.name) orelse return;
        // Generic aggregates are monomorphized on demand (RFC-0005) instead of
        // being laid out at their declaration site.
        if (decl.generics.len > 0) return;
        var fields = try self.alloc.alloc(types.FieldInfo, decl.fields.len);
        for (decl.fields, 0..) |fd, i| {
            for (decl.fields[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, fd.name)) {
                    try self.errf("E0201", fd.span, "duplicate field '{s}' in type '{s}'", .{ fd.name, decl.name });
                }
            }
            const ty = try self.resolveType(fd.ty, fd.span);
            fields[i] = .{ .name = fd.name, .ty = ty, .public = fd.visibility == .public };
        }
        info.fields = fields;
        for (decl.methods) |m| {
            if (info.methods.contains(m.name)) {
                try self.errf("E0201", m.span, "duplicate method '{s}' in type '{s}'", .{ m.name, decl.name });
                continue;
            }
            const self_ty0 = try self.ctx.add(.{ .named = decl.name });
            if (m.generics.len > 0) {
                // RFC-0007: method with its own type params is instantiated per
                // call (combined env: aggregate generics ++ method generics).
                const ctx_key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ decl.name, m.name });
                try self.generic_methods.put(ctx_key, .{
                    .decl = m,
                    .agg_ty = self_ty0,
                    .agg_mangled = decl.name,
                    .agg_generics = decl.generics,
                    .agg_args = &.{},
                });
                try info.methods.put(m.name, m);
                continue;
            }
            try info.methods.put(m.name, m);
            const key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ decl.name, m.name });
            const sig = try self.buildFnSigFor(m, key, self_ty0, null, &.{});
            try self.prog.fn_sigs.put(key, sig);
            try self.method_bodies.append(.{ .decl = m, .self_type = self_ty0 });
        }
    }

    fn fillEnum(self: *Checker, decl: *const ast.EnumDecl) !void {
        const info = self.prog.enums.get(decl.name) orelse return;
        if (decl.generics.len > 0) return; // instantiated on demand (RFC-0005)
        var variants = try self.alloc.alloc(types.VariantInfo, decl.variants.len);
        for (decl.variants, 0..) |v, i| {
            for (decl.variants[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, v.name)) {
                    try self.errf("E0201", v.span, "duplicate enum variant '{s}' in '{s}'", .{ v.name, decl.name });
                }
            }
            const payload = if (v.payload) |p| try self.resolveType(p, v.span) else null;
            variants[i] = .{ .name = v.name, .payload = payload, .tag = @intCast(i) };
        }
        info.variants = variants;
    }

    fn fillInterface(self: *Checker, decl: *const ast.InterfaceDecl) !void {
        // RFC-0019: generic interface declarations are templates; instances are
        // cloned on demand by instantiateGenericInterface.
        if (decl.generics.len > 0) return;
        const info = self.prog.interfaces.get(decl.name) orelse return;
        var names = std.ArrayList([]const u8).init(self.alloc);
        defer names.deinit();
        // Generic interface methods are still E0500 (M2-4) and cannot be vtable
        // slots, so they are not added to method_names.
        for (decl.methods) |m| {
            if (info.methods.contains(m.name)) {
                try self.errf("E0201", m.span, "duplicate interface method '{s}' in '{s}'", .{ m.name, decl.name });
                continue;
            }
            if (m.generics.len > 0) {
                try self.errf("E0500", m.span, "generic interface methods are not supported yet (M2-7)", .{});
                continue;
            }
            try info.methods.put(m.name, m);
            try names.append(m.name);
        }
        info.method_names = try names.toOwnedSlice();
    }

    fn fillImpl(self: *Checker, decl: *const ast.ImplDecl) !void {
        // RFC-0019: resolve the interface instance (`Container<i32>` -> Container$i32).
        var iface_name: []const u8 = decl.interface;
        var iface_info: ?*types.InterfaceInfo = null;
        if (decl.interface_args.len > 0) {
            iface_name = (try self.instantiateGenericInterface(decl.interface, decl.interface_args, decl.span)) orelse return;
            iface_info = self.prog.interfaces.get(iface_name);
            if (iface_info == null) return;
        } else {
            if (self.iface_decls.get(decl.interface)) |d| {
                if (d.generics.len > 0) {
                    try self.errf("E0500", decl.span, "generic interface '{s}' requires type arguments in `impl {s}<...> for ...`", .{ decl.interface, decl.interface });
                    return;
                }
            }
            iface_info = self.prog.interfaces.get(decl.interface) orelse {
                try self.errf("E0201", decl.span, "unknown interface '{s}'", .{decl.interface});
                return;
            };
        }
        const iface = iface_info.?;

        // Resolve the target aggregate instance (`for Box<i32>` -> Box$i32).
        var target_name: []const u8 = decl.target;
        var target_ty: TypeId = types.unknown_type;
        var agg: ?*types.AggregateInfo = null;
        if (decl.target_args.len > 0) {
            target_ty = try self.instantiateGenericAggregate(decl.target, decl.target_args, decl.span);
            if (target_ty == types.unknown_type) return;
            target_name = self.aggregateNameOf(target_ty) orelse {
                try self.errf("E0500", decl.span, "impl target '{s}' must be a struct/class aggregate", .{decl.target});
                return;
            };
            agg = self.prog.aggregates.get(target_name);
        } else {
            if (self.agg_decls.get(decl.target)) |d| {
                if (d.generics.len > 0) {
                    try self.errf("E0500", decl.span, "generic target type '{s}' requires type arguments in `impl ... for {s}<...>`", .{ decl.target, decl.target });
                    return;
                }
            }
            agg = self.prog.aggregates.get(decl.target) orelse {
                try self.errf("E0201", decl.span, "unknown target type '{s}' for impl", .{decl.target});
                return;
            };
            target_ty = try self.ctx.add(.{ .named = decl.target });
        }
        const target_agg = agg orelse return;

        // RFC-0006/0019: at most one impl per (interface instance, target instance).
        if (self.prog.findImpl(iface_name, target_name) != null) {
            try self.errf("E0704", decl.span, "duplicate impl of interface '{s}' for type '{s}'; only one impl per (interface, type) is allowed", .{ iface_name, target_name });
            return;
        }

        // Interface methods in declaration order. Generic instances carry cloned
        // signatures (T substituted); non-generic templates come from the decl.
        var iface_methods = std.ArrayList(*const ast.FnDecl).init(self.alloc);
        defer iface_methods.deinit();
        if (self.iface_decls.get(iface_name)) |d| {
            for (d.methods) |m| {
                if (m.generics.len > 0) continue; // reported by fillInterface
                try iface_methods.append(m);
            }
        } else {
            for (iface.method_names) |mname| {
                if (iface.methods.get(mname)) |m| try iface_methods.append(m);
            }
        }

        var impl_methods = std.ArrayList(types.ImplMethod).init(self.alloc);
        defer impl_methods.deinit();
        for (decl.methods) |m| {
            if (m.generics.len > 0) {
                try self.errf("E0500", m.span, "generic impl methods are not supported yet (M2-7; they need generic interface methods)", .{});
                continue;
            }
            var iface_method: ?*const ast.FnDecl = null;
            for (iface_methods.items) |im| {
                if (std.mem.eql(u8, im.name, m.name)) {
                    iface_method = im;
                    break;
                }
            }
            const im = iface_method orelse {
                try self.errf("E0203", m.span, "interface '{s}' has no method '{s}'", .{ iface_name, m.name });
                if (target_agg.methods.contains(m.name)) {
                    try self.errf("E0201", m.span, "duplicate method '{s}' on type '{s}'", .{ m.name, target_name });
                }
                continue;
            };
            if (target_agg.methods.contains(m.name)) {
                try self.errf("E0201", m.span, "duplicate method '{s}' on type '{s}'", .{ m.name, target_name });
                continue;
            }
            try target_agg.methods.put(m.name, m);
            const key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ target_name, m.name });
            const sig = try self.buildFnSigFor(m, key, target_ty, null, &.{});
            try self.prog.fn_sigs.put(key, sig);
            try self.method_bodies.append(.{ .decl = m, .self_type = target_ty });
            // Signature compatibility: Self -> target instance, interface T already
            // substituted in the instance method clone.
            const iface_sig = try self.buildFnSigFor(im, key, target_ty, null, &.{});
            try self.checkSigCompatName(iface_name, target_name, im, m, iface_sig, sig);
        }
        // Every interface method must be implemented.
        for (iface_methods.items) |im| {
            if (!target_agg.methods.contains(im.name)) {
                try self.errf("E0202", decl.span, "type '{s}' does not implement method '{s}' of interface '{s}'", .{ target_name, im.name, iface_name });
            }
        }
        // Record the impl with vtable slot order = interface declaration order.
        for (iface_methods.items) |im| {
            if (!target_agg.methods.contains(im.name)) continue; // missing -> E0202 above
            const key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ target_name, im.name });
            try impl_methods.append(.{ .name = im.name, .fn_key = key });
        }
        try self.prog.impls.append(.{
            .interface = iface_name,
            .target = target_name,
            .methods = try impl_methods.toOwnedSlice(),
        });
    }

    fn checkSigCompatName(self: *Checker, iface_name: []const u8, target_name: []const u8, iface_m: *const ast.FnDecl, impl_m: *const ast.FnDecl, iface_sig: types.FnSig, impl_sig: types.FnSig) !void {
        _ = iface_m;
        var ok = iface_sig.params.len == impl_sig.params.len and iface_sig.ret == impl_sig.ret;
        if (ok) {
            for (iface_sig.params, impl_sig.params) |a, b| {
                if (a.ty != b.ty) {
                    ok = false;
                    break;
                }
            }
        }
        if (!ok) {
            try self.errf("E0202", impl_m.span, "method '{s}' of impl '{s}' for interface '{s}' does not match the interface signature (expected {d} parameter(s) returning '{s}', found {d} parameter(s) returning '{s}')", .{
                impl_m.name,
                target_name,
                iface_name,
                iface_sig.params.len,
                self.describe(iface_sig.ret),
                impl_sig.params.len,
                self.describe(impl_sig.ret),
            });
        }
    }

    fn collectConsts(self: *Checker, file: *ast.File) !void {
        for (file.items) |item| switch (item) {
            .const_decl => |decl| {
                if (self.prog.error_sets.contains(decl.name)) {
                    try self.errf("E0607", decl.span, "const '{s}' clashes with an error set name; names must be unique", .{decl.name});
                }
                if (self.const_decls.contains(decl.name) or self.fn_decls.contains(decl.name)) {
                    try self.errf("E0201", decl.span, "duplicate definition '{s}'", .{decl.name});
                    continue;
                }
                try self.visibility.put(decl.name, decl.visibility);
                try self.const_decls.put(decl.name, decl);
                try self.const_order.append(decl);
                const ty = if (decl.ty) |t| try self.resolveType(t, decl.span) else types.unknown_type;
                // Provisional entry so forward references to annotated consts work.
                try self.prog.consts.put(decl.name, .{ .name = decl.name, .ty = ty });
            },
            else => {},
        };
    }

    fn checkConsts(self: *Checker) !void {
        for (self.const_order.items) |decl| {
            // The declared type (if any) was resolved once during collection;
            // reuse it to avoid duplicate diagnostics and keep error-code
            // assignment deterministic (source order).
            var ty: TypeId = if (self.prog.consts.get(decl.name)) |ci| ci.ty else types.unknown_type;
            if (decl.ty == null) ty = types.unknown_type;
            if (ty != types.unknown_type) {
                const vt = try self.checkExprExpected(decl.value, ty);
                _ = vt;
                try self.consumeValue(decl.value, ty, decl.span);
            } else {
                var vt = try self.checkExpr(decl.value, null);
                if (tagOf(self.ctx.get(vt)) == .error_union) {
                    try self.errf("E0601", ast.exprSpan(decl.value), "unhandled error union in const '{s}'; consume it with `try`, `catch`, or `match`", .{decl.name});
                }
                if (tagOf(self.ctx.get(vt)) == .void) {
                    // `void` has no value; a C `void const = ...;` cannot exist.
                    try self.errf("E0202", decl.span, "cannot bind a value of type 'void' to const '{s}'; use the expression as a statement", .{decl.name});
                    vt = types.unknown_type;
                }
                if (tagOf(self.ctx.get(vt)) == .null_type) {
                    try self.errf("E0202", decl.span, "cannot infer the type of const '{s}' from `null`; add a type annotation", .{decl.name});
                    vt = types.unknown_type;
                }
                // M3: an unannotated module-level integer const infers the
                // smallest integer type that holds its value — the same ladder
                // as `let` (i32 -> i64 -> u64, else E0202). Without this the
                // emitted `static const int32_t zconst_.. = 5000000000;` is
                // narrowed silently by the C compiler.
                if (tagOf(self.ctx.get(vt)) == .comptime_int) vt = try self.inferIntBinding(decl.value, decl.span, decl.name, "const");
                if (tagOf(self.ctx.get(vt)) == .comptime_float) vt = self.t_f64;
                ty = vt;
            }
            if (self.prog.consts.getPtr(decl.name)) |ci| ci.ty = ty;
            // RFC-0004 M3-19: remember scalar module consts for comptime blocks.
            if (ty != types.unknown_type) {
                switch (tagOf(self.ctx.get(ty))) {
                    .bool_, .int, .char_, .float => {
                        if (self.ctTryConstValue(decl.value)) |cv| try self.const_scalars.put(decl.name, cv);
                    },
                    else => {},
                }
            }
        }
    }

    /// Non-diagnostic constant-fold for module-level const initializers: returns
    /// null when the value is not a compile-time scalar (functions, strings,
    /// aggregates, forward references, ...).
    fn ctTryConstValue(self: *Checker, e: *const ast.Expr) ?CtValue {
        switch (e.*) {
            .int_lit => |x| {
                var buf: [128]u8 = undefined;
                if (x.text.len > buf.len) return null;
                var n: usize = 0;
                for (x.text) |ch| {
                    if (ch == '_') continue;
                    buf[n] = ch;
                    n += 1;
                }
                const v = std.fmt.parseInt(i128, buf[0..n], 0) catch return null;
                return .{ .int = v };
            },
            .bool_lit => |x| return .{ .boolean = x.value },
            .char_lit => |x| return .{ .int = @intCast(x.value) },
            .ident => |x| return self.const_scalars.get(x.name),
            .unary => |x| {
                const v = self.ctTryConstValue(x.operand) orelse return null;
                return switch (x.op) {
                    .neg => switch (v) {
                        .int => |n| .{ .int = -n },
                        else => null,
                    },
                    .not => switch (v) {
                        .boolean => |b| .{ .boolean = !b },
                        else => null,
                    },
                    else => null,
                };
            },
            .binary => |x| {
                const l = self.ctTryConstValue(x.lhs) orelse return null;
                if (x.op == .and_ or x.op == .or_) {
                    if (l != .boolean) return null;
                    if (x.op == .and_ and !l.boolean) return .{ .boolean = false };
                    if (x.op == .or_ and l.boolean) return .{ .boolean = true };
                    const r = self.ctTryConstValue(x.rhs) orelse return null;
                    if (r != .boolean) return null;
                    return .{ .boolean = r.boolean };
                }
                const r = self.ctTryConstValue(x.rhs) orelse return null;
                switch (x.op) {
                    .add, .sub, .mul, .div, .mod => {
                        if (l != .int or r != .int) return null;
                        const a = l.int;
                        const b = r.int;
                        return switch (x.op) {
                            .add => blk: {
                                const o = @addWithOverflow(a, b);
                                if (o[1] != 0) break :blk null;
                                break :blk .{ .int = o[0] };
                            },
                            .sub => blk: {
                                const o = @subWithOverflow(a, b);
                                if (o[1] != 0) break :blk null;
                                break :blk .{ .int = o[0] };
                            },
                            .mul => blk: {
                                const o = @mulWithOverflow(a, b);
                                if (o[1] != 0) break :blk null;
                                break :blk .{ .int = o[0] };
                            },
                            .div => blk: {
                                if (b == 0) break :blk null;
                                break :blk .{ .int = @divTrunc(a, b) };
                            },
                            .mod => blk: {
                                if (b == 0) break :blk null;
                                break :blk .{ .int = @rem(a, b) };
                            },
                            else => null,
                        };
                    },
                    .eq, .ne => {
                        if (l != .int or r != .int) return null;
                        const eq = l.int == r.int;
                        return .{ .boolean = if (x.op == .eq) eq else !eq };
                    },
                    .lt, .le, .gt, .ge => {
                        if (l != .int or r != .int) return null;
                        const a = l.int;
                        const b = r.int;
                        return .{ .boolean = switch (x.op) {
                            .lt => a < b,
                            .le => a <= b,
                            .gt => a > b,
                            .ge => a >= b,
                            else => false,
                        } };
                    },
                    else => return null,
                }
            },
            .comptime_block => {
                const cv = self.prog.comptime_values.get(e) orelse return null;
                if (cv.is_bool) return .{ .boolean = cv.bool_value };
                return .{ .int = cv.int_value };
            },
            else => return null,
        }
    }

    /// `ctTryConstValue` plus a statements-free block/`unsafe` block, whose
    /// value is exactly its tail (`let x = { 5000000000 };`). Used only by the
    /// unannotated-`let` inference ladder, so the annotated narrowing checks
    /// (E0202 via `checkIntConstFits`) keep reporting on the inner literal.
    fn ctTryInferValue(self: *Checker, e: *const ast.Expr) ?CtValue {
        switch (e.*) {
            .block => |b| {
                if (b.stmts.len != 0) return null;
                const tail = b.tail orelse return null;
                return self.ctTryInferValue(tail);
            },
            .unsafe_block => |x| {
                if (x.block.stmts.len != 0) return null;
                const tail = x.block.tail orelse return null;
                return self.ctTryInferValue(tail);
            },
            else => return self.ctTryConstValue(e),
        }
    }

    fn checkBodies(self: *Checker, file: *ast.File) !void {
        for (file.items) |item| switch (item) {
            .fn_decl => |decl| {
                if (decl.body == null) continue;
                if (decl.generics.len > 0) continue; // checked per instantiation
                try self.checkFnBody(decl, null, null);
            },
            else => {},
        };
        for (self.method_bodies.items) |mb| {
            try self.checkFnBody(mb.decl, mb.self_type, null);
        }
        var i: usize = 0;
        while (i < self.pending_agg_bodies.items.len) : (i += 1) {
            const mb = self.pending_agg_bodies.items[i];
            try self.checkFnBody(mb.decl, mb.self_type, null);
        }
    }

    // -- dyn dispatch (RFC-0006) --------------------------------------------

    fn isDynLike(self: *Checker, ty: TypeId) bool {
        if (self.dynInterfaceOf(ty) != null) return true;
        const t = self.ctx.get(ty);
        if (tagOf(t) == .optional) return self.dynInterfaceOf(t.optional) != null;
        return false;
    }

    fn dynInterfaceOf(self: *Checker, ty: TypeId) ?[]const u8 {
        const t = self.ctx.get(ty);
        if (tagOf(t) != .named) return null;
        if (!std.mem.startsWith(u8, t.named, "dyn ")) return null;
        return t.named["dyn ".len..];
    }

    /// Validate that `interface` can be used behind `dyn` (E0706): only the
    /// `self: &Self`/`&mut Self` receiver may mention `Self`; methods must not
    /// have their own type parameters (vtable slots cannot be generic).
    fn checkInterfaceDynUsable(self: *Checker, iface_name: []const u8, span: Span) !void {
        // Non-generic interfaces: inspect the declaration template (available
        // during collectFns, before fillInterface runs). Generic instances: use
        // the cloned methods (T already substituted, Self preserved).
        var methods = std.ArrayList(*const ast.FnDecl).init(self.alloc);
        defer methods.deinit();
        if (self.iface_decls.get(iface_name)) |decl| {
            for (decl.methods) |m| try methods.append(m);
        } else if (self.prog.interfaces.get(iface_name)) |info| {
            for (info.method_names) |mname| {
                if (info.methods.get(mname)) |m| try methods.append(m);
            }
        } else return;
        for (methods.items) |m| {
            if (m.generics.len > 0) {
                try self.errf("E0706", span, "interface '{s}' cannot be used behind `dyn`: method '{s}' has its own type parameters (vtable slots cannot be generic); use static dispatch", .{ iface_name, m.name });
                continue;
            }
            var bad = false;
            for (m.params, 0..) |p, i| {
                if (p.is_self and i == 0) continue; // receiver `&Self` is allowed
                if (typeRefContainsSelf(p.ty)) {
                    bad = true;
                    break;
                }
            }
            if (!bad) {
                if (m.ret) |r| {
                    if (typeRefContainsSelf(r)) bad = true;
                }
            }
            if (bad) {
                try self.errf("E0706", span, "interface '{s}' cannot be used behind `dyn`: method '{s}' uses `Self` outside the receiver; vtable methods may only take `&Self`/`&mut Self` as the receiver", .{ iface_name, m.name });
            }
        }
    }

    /// `&T`/`&mut T` (where T implements iface) or `dyn iface` -> `dyn iface`.
    fn coerceToDyn(self: *Checker, actual: TypeId, expected: TypeId, iface: []const u8, span: Span) !TypeId {
        if (self.dynInterfaceOf(actual)) |actual_iface| {
            if (std.mem.eql(u8, actual_iface, iface)) return expected;
            try self.errf("E0202", span, "cannot convert '{s}' to '{s}'; only the same `dyn` interface is assignable", .{ self.describe(actual), self.describe(expected) });
            return actual;
        }
        const at = self.ctx.get(actual);
        switch (at) {
            .ptr => |p| return self.coerceBorrowToDyn(p.child, expected, iface, span),
            .named => |n| {
                if (self.prog.implements(iface, n)) {
                    try self.errf("E0705", span, "cannot construct '{s}' from a concrete value of type '{s}' (would copy/own it); borrow it: `&value`", .{ self.describe(expected), n });
                } else {
                    try self.errf("E0705", span, "type '{s}' does not implement interface '{s}'; add `impl {s} for {s}` before constructing '{s}'", .{ n, iface, iface, n, self.describe(expected) });
                }
                return actual;
            },
            else => {
                try self.errf("E0202", span, "expected '{s}', found '{s}'; `dyn` can only be constructed from `&T`/`&mut T` (and other `dyn` values)", .{ self.describe(expected), self.describe(actual) });
                return actual;
            },
        }
    }

    fn coerceBorrowToDyn(self: *Checker, child: TypeId, expected: TypeId, iface: []const u8, span: Span) !TypeId {
        const ct = self.ctx.get(child);
        if (tagOf(ct) == .named) {
            if (self.prog.implements(iface, ct.named)) return expected;
            try self.errf("E0705", span, "type '{s}' does not implement interface '{s}'; add `impl {s} for {s}` before constructing '{s}'", .{ ct.named, iface, iface, ct.named, self.describe(expected) });
            return child;
        }
        try self.errf("E0202", span, "cannot construct '{s}' from a reference to '{s}'; `dyn` requires a reference to a concrete type that implements the interface", .{ self.describe(expected), self.describe(child) });
        return child;
    }

    /// Resolve an interface method declaration (static signature source).
    fn interfaceMethodDecl(self: *Checker, iface_name: []const u8, method: []const u8) ?*const ast.FnDecl {
        if (self.iface_decls.get(iface_name)) |decl| {
            for (decl.methods) |m| {
                if (std.mem.eql(u8, m.name, method)) return m;
            }
            return null;
        }
        const info = self.prog.interfaces.get(iface_name) orelse return null;
        return info.methods.get(method);
    }

    fn buildDynMethodSig(self: *Checker, iface_name: []const u8, base_ty: TypeId, mdecl: *const ast.FnDecl) !types.FnSig {
        const key = try std.fmt.allocPrint(self.alloc, "dyn {s}.{s}", .{ iface_name, mdecl.name });
        return self.buildFnSigFor(mdecl, key, base_ty, null, &.{});
    }

    /// Indirect call through `dyn Interface`: parameters/return follow the
    /// interface declaration; the receiver is the implicit first argument.
    fn callDynMethod(self: *Checker, call: anytype, fld: anytype, base_ty: TypeId, iface_name: []const u8) !TypeId {
        const mdecl = self.interfaceMethodDecl(iface_name, fld.name) orelse {
            try self.errf("E0203", fld.span, "interface '{s}' has no method '{s}'", .{ iface_name, fld.name });
            for (call.args) |arg| _ = try self.checkExpr(arg, null);
            return types.unknown_type;
        };
        if (mdecl.generics.len > 0) {
            try self.errf("E0706", fld.span, "interface method '{s}' has its own type parameters and cannot be called through `dyn` (vtable slots cannot be generic)", .{fld.name});
            for (call.args) |arg| _ = try self.checkExpr(arg, null);
            return types.unknown_type;
        }
        const sig = try self.buildDynMethodSig(iface_name, base_ty, mdecl);
        const ret = try self.checkArgsAgainstSig(call, sig, mdecl.name);
        try self.setCalleeFuncType(call.callee, sig);
        return ret;
    }

    // -- function signatures / bodies --------------------------------------

    /// Record the concrete error set (or "" for inferred `!T`) of a function
    /// signature; keyed exactly like Program.fn_sigs (free fn name, "Type.method",
    /// or mangled generic instantiation name).
    fn registerFnErrorSet(self: *Checker, key: []const u8, decl: *const ast.FnDecl) !void {
        if (self.prog.fn_error_sets.contains(key)) return;
        const r = decl.ret orelse return;
        switch (r.*) {
            .error_set_union => |x| try self.prog.fn_error_sets.put(key, x.set),
            .error_union => try self.prog.fn_error_sets.put(key, ""),
            else => {},
        }
    }

    fn declaredSetOfDecl(self: *Checker, decl: *const ast.FnDecl) ?[]const u8 {
        const r = decl.ret orelse return null;
        switch (r.*) {
            .error_set_union => |x| {
                if (self.prog.error_sets.contains(x.set)) return x.set;
                return null;
            },
            else => return null,
        }
    }

    fn buildFnSigFor(self: *Checker, decl: *const ast.FnDecl, key_name: []const u8, self_type: ?TypeId, subst: ?*std.StringHashMap(TypeId), type_arg_names: []const []const u8) !types.FnSig {
        const saved_self = self.cur_self_type;
        const saved_subst = self.active_subst;
        self.cur_self_type = self_type;
        self.active_subst = subst;
        defer {
            self.cur_self_type = saved_self;
            self.active_subst = saved_subst;
        }
        var params = try self.alloc.alloc(types.ParamInfo, decl.params.len);
        for (decl.params, 0..) |p, i| {
            const ty = try self.resolveType(p.ty, p.span);
            params[i] = .{ .name = p.name, .ty = ty, .mutable = p.is_mut };
        }
        const ret = if (decl.ret) |r| try self.resolveType(r, decl.span) else self.t_void;
        try self.registerFnErrorSet(key_name, decl);
        return .{ .name = key_name, .params = params, .ret = ret, .decl = decl, .type_arg_names = type_arg_names };
    }

    fn resolveParamsFor(self: *Checker, decl: *const ast.FnDecl, self_type: ?TypeId, subst: ?*std.StringHashMap(TypeId)) ![]types.ParamInfo {
        const saved_self = self.cur_self_type;
        const saved_subst = self.active_subst;
        self.cur_self_type = self_type;
        self.active_subst = subst;
        defer {
            self.cur_self_type = saved_self;
            self.active_subst = saved_subst;
        }
        var params = try self.alloc.alloc(types.ParamInfo, decl.params.len);
        for (decl.params, 0..) |p, i| {
            const ty = try self.resolveType(p.ty, p.span);
            params[i] = .{ .name = p.name, .ty = ty, .mutable = p.is_mut };
        }
        return params;
    }

    fn resolveRetFor(self: *Checker, decl: *const ast.FnDecl, self_type: ?TypeId, subst: ?*std.StringHashMap(TypeId)) !TypeId {
        const saved_self = self.cur_self_type;
        const saved_subst = self.active_subst;
        self.cur_self_type = self_type;
        self.active_subst = subst;
        defer {
            self.cur_self_type = saved_self;
            self.active_subst = saved_subst;
        }
        return if (decl.ret) |r| try self.resolveType(r, decl.span) else self.t_void;
    }

    fn checkFnBody(self: *Checker, decl: *const ast.FnDecl, self_type: ?TypeId, subst: ?*std.StringHashMap(TypeId)) !void {
        const body = decl.body orelse return;
        // Reuse the signature already resolved during declaration collection so
        // type diagnostics are emitted once. Generic instantiations (subst != null)
        // must be resolved with the concrete substitution.
        var existing: ?types.FnSig = null;
        if (subst == null) {
            const key = if (self_type) |stid| blk: {
                const agg_name = switch (self.ctx.get(stid)) {
                    .named => |n| n,
                    else => decl.name,
                };
                break :blk try self.methodKey(agg_name, decl);
            } else decl.name;
            // M3-94: a merged program can contain same-named functions from different modules
            // (Z has no module-qualified private names). If the stored signature has a different
            // arity it belongs to another module's function: ignore it and resolve this decl's
            // own signature instead of indexing out of bounds below.
            if (self.prog.fn_sigs.get(key)) |sig| {
                if (sig.params.len == decl.params.len) existing = sig;
            }
        }
        const ret = if (existing) |sig| sig.ret else try self.resolveRetFor(decl, self_type, subst);
        const params = if (existing) |sig| sig.params else try self.resolveParamsFor(decl, self_type, subst);
        self.pushScope();
        defer self.popScope();
        for (decl.params, params) |p, pi| {
            var mutable = p.is_mut;
            if (p.is_self) mutable = false; // `self` itself is not rebindable; field writes use pointer mutability
            const name = if (p.name.len == 0) (if (p.is_self) "self" else "arg") else p.name;
            _ = try self.declareSymbol(name, pi.ty, mutable, if (p.is_self) .self_ else .param, p.span);
        }
        try self.fn_stack.append(.{
            .name = decl.name,
            .ret = ret,
            .is_fallible = tagOf(self.ctx.get(ret)) == .error_union,
            .self_type = self_type,
            .subst = subst,
            .declared_set = self.declaredSetOfDecl(decl),
        });
        defer _ = self.fn_stack.pop();
        self.stmt_serial += 1;
        const res = try self.checkBlock(body, ret);
        try self.checkFnResult(decl, ret, res);
    }

    fn checkFnResult(self: *Checker, decl: *const ast.FnDecl, ret: TypeId, res: BlockResult) !void {
        const fallible = tagOf(self.ctx.get(ret)) == .error_union;
        const inner = if (fallible) self.ctx.get(ret).error_union else ret;
        if (res.has_tail) {
            const tail = decl.body.?.tail.?;
            const tail_ty = res.ty;
            if (self.isErrorType(tail_ty)) return;
            if (!fallible and self.isVoidLike(ret)) {
                // The trailing expression's value is discarded in a void body;
                // only an unconsumed error union is an error here.
                if (tagOf(self.ctx.get(tail_ty)) == .error_union and !self.isErrorValueExpr(tail)) {
                    try self.errf("E0601", ast.exprSpan(tail), "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(tail_ty)});
                }
                return;
            }
            if (fallible) {
                if (tagOf(self.ctx.get(tail_ty)) == .error_union) {
                    try self.checkErrorPropagation(tail, ast.exprSpan(tail), "`return`");
                    try self.consumeValue(tail, tail_ty, ast.exprSpan(tail));
                    return;
                }
                _ = try self.expectValue(tail, tail_ty, inner, ast.exprSpan(tail));
            } else {
                _ = try self.expectValue(tail, tail_ty, ret, ast.exprSpan(tail));
            }
            try self.consumeValue(tail, tail_ty, ast.exprSpan(tail));
            return;
        }
        if (res.diverges) return;
        if (self.isVoidLike(ret)) return;
        try self.errf("E0202", decl.span, "function '{s}' must return a value of type '{s}'", .{ decl.name, self.describe(ret) });
    }

    // =======================================================================
    // Statements
    // =======================================================================

    fn checkBlock(self: *Checker, block: *ast.Block, expected: ?TypeId) anyerror!BlockResult {
        self.pushScope();
        defer self.popScope();
        var diverges = false;
        for (block.stmts) |s| {
            const d = try self.checkStmt(s);
            diverges = d;
        }
        if (block.tail) |tail| {
            self.stmt_serial += 1;
            const ty = try self.checkExpr(tail, expected);
            return .{ .ty = ty, .has_tail = true, .diverges = false };
        }
        return .{ .ty = self.t_void, .has_tail = false, .diverges = diverges };
    }

    /// RFC-0009: `spawn f(args);` / `detach f(args);`.
    /// `stmt.callee` is the *call expression* (Lead-confirmed contract v1.9).
    fn checkSpawnStmt(self: *Checker, x: anytype) !void {
        const spawn_word: []const u8 = if (x.detach) "detach" else "spawn";
        const call_expr: *ast.Expr = x.callee;
        var is_call = false;
        var is_named_fn = false;
        var ret_ty: TypeId = types.unknown_type;
        switch (call_expr.*) {
            .call => |call| {
                is_call = true;
                // Reuse the normal call checker: signature checking, argument
                // moves, generic instantiation and Program.call_mangled all
                // behave exactly like a regular call.
                ret_ty = try self.checkExpr(call_expr, null);
                is_named_fn = self.calleeDeclOf(call.callee) != null;
                if (is_named_fn) try self.checkSpawnArgSend(call_expr, spawn_word);
                if (!is_named_fn) {
                    try self.errf("E0713", x.span, "{s} target must be a statically-resolvable named function or method; function values/closures are M3", .{spawn_word});
                }
            },
            else => {
                try self.errf("E0713", x.span, "{s} target must be a named function call, e.g. `{s} f(args);`", .{ spawn_word, spawn_word });
                _ = try self.checkExpr(call_expr, null);
            },
        }
        if (x.detach) {
            if (is_call and is_named_fn) {
                if (tagOf(self.ctx.get(ret_ty)) != .void) {
                    try self.errf("E0712", x.span, "`detach` target must be non-fallible and return 'void', found '{s}'; use `spawn` inside `scope` for fallible tasks", .{self.describe(ret_ty)});
                }
            }
            return;
        }
        if (self.scope_depth == 0) {
            try self.errf("E0710", x.span, "`spawn` is only allowed inside a `scope {{ ... }}` block", .{});
        }
        if (is_call and is_named_fn) {
            const fallible = tagOf(self.ctx.get(ret_ty)) == .error_union;
            if (fallible) {
                if (self.currentFn()) |f| {
                    if (!f.is_fallible) {
                        try self.errf("E0711", x.span, "cannot `spawn` fallible task from non-fallible function '{s}'; its error cannot propagate (make the function return !T or use `detach`)", .{f.name});
                    }
                }
            }
        }
    }

    fn checkStmt(self: *Checker, s: *const ast.Stmt) !bool {
        self.stmt_serial += 1;
        switch (s.*) {
            .let_decl => |x| {
                try self.checkLet(s, x);
                return false;
            },
            .expr_stmt => |x| {
                const ty = try self.checkExpr(x.expr, null);
                if (self.isErrorType(ty)) {
                    try self.errf("E0601", x.span, "error value is not handled; return it from a fallible function or use `catch`", .{});
                } else if (tagOf(self.ctx.get(ty)) == .error_union) {
                    if (self.in_try_block > 0) {
                        // Block-level try auto-propagates statement-position fallible calls.
                        try self.checkErrorPropagation(x.expr, x.span, "implicit propagation inside a block-level `try`");
                    } else {
                        try self.errf("E0601", x.span, "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(ty)});
                    }
                }
                return self.exprDiverges(x.expr);
            },
            .assign => |x| {
                try self.checkAssign(x);
                return false;
            },
            .return_stmt => |x| {
                try self.checkReturn(x);
                return true;
            },
            .break_stmt => |x| {
                if (self.loop_depth == 0) {
                    try self.errf("E0202", x.span, "`break` outside of a loop", .{});
                }
                return true;
            },
            .continue_stmt => |x| {
                if (self.loop_depth == 0) {
                    try self.errf("E0202", x.span, "`continue` outside of a loop", .{});
                }
                return true;
            },
            .defer_stmt => |x| {
                if (self.loop_depth > 0) {
                    try self.errf("E0703", x.span, "`defer` inside a loop body is not supported in M1; hoist it outside the loop", .{});
                }
                // The deferred statement runs later; borrows it introduces are
                // temporaries of that eventual execution, not of this point in
                // the enclosing block.
                const saved_escape = self.borrow_escape;
                self.borrow_escape = false;
                self.pushScope();
                const body_diverges = self.checkStmt(x.body) catch |e| {
                    self.popScope();
                    self.borrow_escape = saved_escape;
                    return e;
                };
                self.popScope();
                self.borrow_escape = saved_escape;
                self.stmt_serial += 1;
                _ = body_diverges;
                return false;
            },
            .spawn_stmt => |x| {
                try self.checkSpawnStmt(x);
                return false;
            },
            .while_stmt => |x| {
                _ = try self.checkExprExpected(x.cond, self.t_bool);
                self.loop_depth += 1;
                defer self.loop_depth -= 1;
                _ = try self.checkBlock(x.body, null);
                return false;
            },
            .for_stmt => |x| {
                var iter_ty = try self.checkExpr(x.iter, null);
                if (try self.autoPropagated(x.iter, iter_ty)) |inner| {
                    iter_ty = inner;
                } else if (tagOf(self.ctx.get(iter_ty)) == .error_union) {
                    try self.errf("E0601", ast.exprSpan(x.iter), "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(iter_ty)});
                }
                const elem = self.elementTypeOf(iter_ty) orelse blk: {
                    try self.errf("E0202", ast.exprSpan(x.iter), "cannot iterate over a value of type '{s}'; expected `[]T`, `[N]T`, or `str`", .{self.describe(iter_ty)});
                    break :blk types.unknown_type;
                };
                const binding_ty = if (tagOf(self.ctx.get(iter_ty)) == .str) self.t_char else elem;
                self.pushScope();
                defer self.popScope();
                _ = try self.declareSymbol(x.binding, binding_ty, false, .local, x.span);
                self.loop_depth += 1;
                defer self.loop_depth -= 1;
                _ = try self.checkBlock(x.body, null);
                return false;
            },
            .block_stmt => |x| {
                const res = try self.checkBlock(x.block, null);
                return res.diverges;
            },
        }
    }

    fn checkLet(self: *Checker, s: *const ast.Stmt, x: anytype) !void {
        _ = s;
        const span = x.span;
        var declared: ?TypeId = null;
        if (x.ty) |tref| {
            declared = try self.resolveType(tref, span);
            if (tagOf(self.ctx.get(declared.?)) == .error_union) {
                try self.errf("E0601", span, "cannot bind a fallible value; consume it with `try`, `catch`, or `match`", .{});
            }
        }
        var binding_ty: TypeId = declared orelse types.unknown_type;
        if (x.init) |init| {
            const prev_escape = self.borrow_escape;
            // Only a borrow that *is* the initializer (`let r = &x;`) extends to
            // the block; borrows nested inside a call (`let ok = f(&x);`) are
            // call temporaries and keep statement liveness (RFC-0010 e2e uses
            // `let ok = try_send_ok(&c, v);` followed by `c.free()`).
            self.borrow_escape = switch (init.*) {
                .unary => |u| u.op == .addr_of or u.op == .addr_of_mut,
                else => false,
            };
            defer self.borrow_escape = prev_escape;
            // `let d: dyn I = &mut q;` — the dyn value is a non-owning borrow;
            // M1 tracks borrow liveness per statement, so a dyn coercion from an
            // explicit borrow must not lock the source for the whole block.
            if (declared) |dt| {
                if (self.isDynLike(dt)) {
                    switch (init.*) {
                        .unary => |u| {
                            if (u.op == .addr_of or u.op == .addr_of_mut) self.borrow_escape = false;
                        },
                        else => {},
                    }
                }
            }
            if (declared) |dt| {
                const vt = try self.checkExpr(init, dt);
                _ = try self.expectValue(init, vt, dt, ast.exprSpan(init));
                try self.consumeValue(init, dt, ast.exprSpan(init));
                binding_ty = dt;
            } else {
                var vt = try self.checkExpr(init, null);
                if (isScopeExpr(init)) {
                    try self.errf("E0714", ast.exprSpan(init), "`scope {{ ... }}` has type 'void' in M2-9a and cannot be bound to a variable; use it as a statement", .{});
                    vt = types.unknown_type;
                } else if (self.isErrorValueExpr(init)) {
                    try self.errf("E0601", ast.exprSpan(init), "error value is not handled; return it from a fallible function or use `catch`", .{});
                } else if (tagOf(self.ctx.get(vt)) == .error_union) {
                    if (try self.autoPropagated(init, vt)) |inner| {
                        // Block-level try: the call is implicitly `try`-ed.
                        vt = inner;
                    } else {
                        try self.errf("E0601", ast.exprSpan(init), "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(vt)});
                    }
                }
                if (tagOf(self.ctx.get(vt)) == .void) {
                    // `void` has no value; a C `void x = ...;` cannot exist.
                    // Force statement usage (e.g. `f() catch ...;`).
                    try self.errf("E0202", span, "cannot bind a value of type 'void' to '{s}'; use the expression as a statement", .{x.name});
                    vt = types.unknown_type;
                }
                if (tagOf(self.ctx.get(vt)) == .null_type) {
                    try self.errf("E0202", span, "cannot infer the type of '{s}' from `null`; add a type annotation like `?T`", .{x.name});
                    vt = types.unknown_type;
                }
                // M3: an unannotated integer binding infers the smallest type
                // that holds the value (i32 / i64 / u64), not a blanket i32.
                if (tagOf(self.ctx.get(vt)) == .comptime_int) vt = try self.inferIntBinding(init, span, x.name, "binding");
                if (tagOf(self.ctx.get(vt)) == .comptime_float) vt = self.t_f64;
                binding_ty = vt;
                try self.consumeValue(init, vt, ast.exprSpan(init));
            }
        } else if (declared == null) {
            try self.errf("E0202", span, "`{s}` requires a type annotation or an initializer", .{if (x.is_var) "var" else "let"});
        }
        if (!std.mem.eql(u8, x.name, "_")) {
            _ = try self.declareSymbol(x.name, binding_ty, x.is_var, .local, x.span);
        }
    }

    fn checkAssign(self: *Checker, x: anytype) !void {
        const lv = try self.analyzeLValue(x.target);
        if (!lv.valid) {
            _ = try self.checkExpr(x.value, null);
            return;
        }
        try self.prog.setTypeOf(x.target, lv.ty);
        if (!lv.mutable) {
            const root_name = if (lv.root) |r| r.name else "target";
            const kind = if (lv.root) |r| r.kind else .local;
            switch (kind) {
                .param => try self.errf("E0301", x.span, "cannot assign to immutable parameter '{s}'; declare it as `mut {s}: {s}`", .{ root_name, root_name, self.describe(lv.ty) }),
                .self_ => try self.errf("E0301", x.span, "cannot assign through a shared reference `self`; the method receiver must be `&mut`", .{}),
                else => try self.errf("E0301", x.span, "cannot assign to immutable binding '{s}'; declare it with `var`", .{root_name}),
            }
        } else if (lv.root) |root| {
            try self.checkNoBorrowForMutation(root, "assign to", x.span);
        }
        const vt = try self.checkExpr(x.value, lv.ty);
        switch (x.op) {
            .assign => {
                _ = try self.expectValue(x.value, vt, lv.ty, ast.exprSpan(x.value));
            },
            else => {
                if (!self.isNumericType(lv.ty)) {
                    try self.errf("E0202", x.span, "compound assignment requires a numeric target, found '{s}'", .{self.describe(lv.ty)});
                }
                _ = try self.expectValue(x.value, vt, lv.ty, ast.exprSpan(x.value));
            },
        }
        try self.consumeValue(x.value, lv.ty, ast.exprSpan(x.value));
        if (lv.root) |root| root.moved = false;
    }

    fn checkReturn(self: *Checker, x: anytype) !void {
        const fn_ctx = self.currentFn() orelse {
            try self.errf("E0201", x.span, "`return` outside of a function", .{});
            return;
        };
        const ret = fn_ctx.ret;
        const fallible = fn_ctx.is_fallible;
        if (x.value) |value| {
            if (!fallible and self.isVoidLike(ret)) {
                try self.errf("E0202", x.span, "function '{s}' returns void but a value is given", .{fn_ctx.name});
                _ = try self.checkExpr(value, null);
                return;
            }
            if (fallible) {
                const inner = self.ctx.get(ret).error_union;
                if (self.errorLitOf(value)) |name| {
                    _ = try self.registerError(name);
                    try self.checkErrorLiteralMembership(name, ast.exprSpan(value));
                    const ty = try self.checkExpr(value, ret);
                    _ = ty;
                    return;
                }
                const vt = try self.checkExpr(value, ret);
                if (self.isErrorType(vt)) {
                    try self.checkErrorPropagation(value, ast.exprSpan(value), "`return`");
                    try self.consumeValue(value, vt, ast.exprSpan(value));
                    return;
                }
                if (tagOf(self.ctx.get(vt)) == .error_union) {
                    try self.checkErrorPropagation(value, ast.exprSpan(value), "`return`");
                    try self.consumeValue(value, vt, ast.exprSpan(value));
                    return;
                }
                _ = try self.expectValue(value, vt, inner, ast.exprSpan(value));
                try self.consumeValue(value, vt, ast.exprSpan(value));
            } else {
                if (self.isErrorValueExpr(value)) {
                    try self.errf("E0601", ast.exprSpan(value), "cannot return an error value from non-fallible function '{s}'; change its return type to `!T`", .{fn_ctx.name});
                    _ = try self.checkExpr(value, null);
                    return;
                }
                const vt = try self.checkExpr(value, ret);
                _ = try self.expectValue(value, vt, ret, ast.exprSpan(value));
                try self.consumeValue(value, vt, ast.exprSpan(value));
            }
        } else {
            if (!self.isVoidLike(ret)) {
                try self.errf("E0202", x.span, "function '{s}' must return a value of type '{s}'", .{ fn_ctx.name, self.describe(ret) });
            }
        }
    }

    // =======================================================================
    // Expressions
    // =======================================================================

    fn checkExpr(self: *Checker, e: *ast.Expr, expected: ?TypeId) anyerror!TypeId {
        const ty = try self.dispatchExpr(e, expected);
        try self.prog.setTypeOf(e, ty);
        return ty;
    }

    fn dispatchExpr(self: *Checker, e: *ast.Expr, expected: ?TypeId) anyerror!TypeId {
        if (self.errorLitOf(e)) |name| {
            try self.checkBareErrorPayload(name, ast.exprSpan(e));
            return self.errorLitType(name, expected, ast.exprSpan(e));
        }
        return switch (e.*) {
            .int_lit => |x| self.intLitType(x, expected),
            .float_lit => |x| self.floatLitType(x, expected),
            .string_lit => self.t_str,
            .char_lit => self.t_char,
            .bool_lit => self.t_bool,
            .null_lit => self.t_null,
            .ident => |x| self.exprIdent(x),
            .self_ref => self.exprSelfRef(e),
            .field => |x| self.exprField(e, x),
            .index => |x| self.exprIndex(x),
            .slice_expr => |x| self.exprSlice(x),
            .call => |x| self.exprCall(e, x, expected),
            .unary => |x| self.exprUnary(x),
            .binary => |x| self.exprBinary(x),
            .struct_init => |x| self.exprStructInit(x, expected),
            .array_lit => |x| self.exprArrayLit(x),
            .enum_lit => |x| self.exprEnumLit(x, expected),
            .cast => |x| self.exprCast(x),
            .try_expr => |x| self.exprTry(x),
            .try_block => |x| self.exprTryBlock(x, expected),
            .catch_expr => |x| self.exprCatch(x, expected),
            .orelse_expr => |x| self.exprOrelse(x),
            .unwrap => |x| self.exprUnwrap(x),
            .builtin => |x| self.exprBuiltin(x),
            .if_expr => |x| self.exprIf(x, expected),
            .match_expr => |x| self.exprMatch(x, expected),
            .block => |x| blk: {
                const res = try self.checkBlock(x, expected);
                if (res.diverges and !res.has_tail) break :blk types.unknown_type;
                break :blk res.ty;
            },
            .unsafe_block => |x| blk: {
                self.unsafe_depth += 1;
                defer self.unsafe_depth -= 1;
                const res = try self.checkBlock(x.block, expected);
                if (res.diverges and !res.has_tail) break :blk types.unknown_type;
                break :blk res.ty;
            },
            .scope_block => |x| blk: {
                // RFC-0009: scope body is checked as a normal block; `spawn`
                // inside it is legal. M2-9a scope has type void.
                self.scope_depth += 1;
                defer self.scope_depth -= 1;
                const res = try self.checkBlock(x.body, null);
                _ = res;
                break :blk self.t_void;
            },
            .comptime_block => |x| self.exprComptimeBlock(e, x, expected),
        };
    }

    // -- comptime block evaluator (RFC-0004 / M3-15) ------------------------

    fn exprComptimeBlock(self: *Checker, e: *ast.Expr, x: anytype, expected: ?TypeId) !TypeId {
        var env = CtEnv{
            .scopes = std.ArrayList(std.StringHashMap(CtVar)).init(self.alloc),
            .block_span = x.span,
        };
        defer {
            for (env.scopes.items) |*sc| sc.deinit();
            env.scopes.deinit();
        }
        const val = self.ctEvalBlock(&env, x.block) catch |err| switch (err) {
            error.CtAbort => return types.unknown_type,
            else => return err,
        };
        const exp = if (expected) |ex| self.valueExpected(ex) else null;
        var context_mismatch = false;
        switch (val) {
            .str => |sv| {
                if (exp) |t| {
                    if (tagOf(self.ctx.get(t)) != .str and tagOf(self.ctx.get(t)) != .unknown) {
                        try self.errf("E0202", x.span, "comptime block produces 'str' but the context expects '{s}'", .{self.describe(t)});
                        context_mismatch = true;
                    }
                }
                try self.prog.comptime_values.put(e, .{ .str_value = try self.alloc.dupe(u8, sv) });
                return if (context_mismatch) types.unknown_type else self.t_str;
            },
            .void_ => {
                try self.errf("E0512", x.span, "comptime block must produce a value (integer or bool)", .{});
                return types.unknown_type;
            },
            .boolean => |b| {
                if (exp) |t| {
                    if (tagOf(self.ctx.get(t)) != .bool_ and tagOf(self.ctx.get(t)) != .unknown) {
                        try self.errf("E0202", x.span, "comptime block produces 'bool' but the context expects '{s}'", .{self.describe(t)});
                        context_mismatch = true;
                    }
                }
                try self.prog.comptime_values.put(e, .{ .is_bool = true, .bool_value = b });
                return if (context_mismatch) types.unknown_type else self.t_bool;
            },
            .array => |items| {
                const exp_t = exp orelse {
                    try self.errf("E0512", x.span, "comptime array result requires an expected array type annotation such as `[N]T`", .{});
                    return types.unknown_type;
                };
                const et = self.ctx.get(exp_t);
                if (tagOf(et) != .array) {
                    try self.errf("E0512", x.span, "comptime array result requires an expected array type `[N]T`, found '{s}'", .{self.describe(exp_t)});
                    return types.unknown_type;
                }
                if (!self.isIntegerType(et.array.elem)) {
                    try self.errf("E0512", x.span, "comptime array element type must be an integer type, found '{s}'", .{self.describe(et.array.elem)});
                    return types.unknown_type;
                }
                if (et.array.len != items.len) {
                    try self.errf("E0202", x.span, "comptime array length {d} does not match the expected type '{s}'", .{ items.len, self.describe(exp_t) });
                    return types.unknown_type;
                }
                for (items) |item| {
                    if (!self.ctIntFits(et.array.elem, item)) {
                        try self.errf("E0202", x.span, "comptime array element {d} does not fit in element type '{s}'", .{ item, self.describe(et.array.elem) });
                        return types.unknown_type;
                    }
                }
                try self.prog.comptime_values.put(e, .{ .array_items = try self.alloc.dupe(i128, items) });
                return exp_t;
            },
            .int => |v| {
                var result: TypeId = self.t_i64;
                if (exp) |t| {
                    switch (tagOf(self.ctx.get(t))) {
                        .bool_ => try self.errf("E0202", x.span, "comptime block produces integer {d} but the context expects 'bool'", .{v}),
                        .unknown => {},
                        else => {
                            if (self.isIntegerType(t) and self.ctIntFits(t, v)) {
                                result = t;
                            } else if (self.isIntegerType(t)) {
                                // Value does not fit the expected type: fall back to i64.
                                result = self.t_i64;
                            } else {
                                try self.errf("E0202", x.span, "comptime block produces an integer value {d} but the context expects '{s}'", .{ v, self.describe(t) });
                                context_mismatch = true;
                            }
                        },
                    }
                }
                try self.prog.comptime_values.put(e, .{ .is_bool = false, .int_value = v });
                return if (context_mismatch) types.unknown_type else result;
            },
        }
    }

    fn ctIntFits(self: *Checker, t: TypeId, v: i128) bool {
        const ty = self.ctx.get(t);
        if (tagOf(ty) != .int) return false;
        const bits: u32 = ty.int.bits;
        if (bits == 0 or bits > 127) return false;
        if (ty.int.signed) {
            const lo = -(@as(i128, 1) << @intCast(bits - 1));
            const hi = (@as(i128, 1) << @intCast(bits - 1)) - 1;
            return v >= lo and v <= hi;
        }
        if (v < 0) return false;
        const hi = (@as(i128, 1) << @intCast(bits)) - 1;
        return v <= hi;
    }

    fn ctTick(self: *Checker, env: *CtEnv) !void {
        if (env.steps >= comptime_step_budget) {
            if (!env.budget_hit) {
                env.budget_hit = true;
                try self.errf("E0511", env.block_span, "comptime evaluation exceeded step budget ({d})", .{comptime_step_budget});
            }
            return error.CtAbort;
        }
        env.steps += 1;
    }

    fn ctPushScope(self: *Checker, env: *CtEnv) !void {
        try env.scopes.append(std.StringHashMap(CtVar).init(self.alloc));
    }

    fn ctPopScope(self: *Checker, env: *CtEnv) void {
        _ = self;
        if (env.scopes.pop()) |sc| {
            var s = sc;
            s.deinit();
        }
    }

    fn ctDeclare(self: *Checker, env: *CtEnv, name: []const u8, v: CtVar) !void {
        _ = self;
        const sc = &env.scopes.items[env.scopes.items.len - 1];
        try sc.put(name, v);
    }

    fn ctLookup(self: *Checker, env: *CtEnv, name: []const u8) ?*CtVar {
        _ = self;
        var i = env.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (env.scopes.items[i].getPtr(name)) |v| return v;
        }
        return null;
    }

    fn ctUnsupported(self: *Checker, span: Span, what: []const u8) anyerror!void {
        try self.errf("E0512", span, "comptime expression not supported: {s}", .{what});
        return error.CtAbort;
    }

    fn ctAsBool(self: *Checker, v: CtValue, span: Span) !bool {
        return switch (v) {
            .boolean => |b| b,
            else => blk: {
                try self.ctUnsupported(span, "condition must be a compile-time bool");
                break :blk false;
            },
        };
    }

    fn ctAsInt(self: *Checker, v: CtValue, span: Span) !i128 {
        return switch (v) {
            .int => |n| n,
            else => blk: {
                try self.ctUnsupported(span, "expected a compile-time integer operand");
                break :blk 0;
            },
        };
    }

    fn ctEvalBlock(self: *Checker, env: *CtEnv, b: *ast.Block) anyerror!CtValue {
        try self.ctPushScope(env);
        defer self.ctPopScope(env);
        for (b.stmts) |st| {
            try self.ctEvalStmt(env, st);
            if (env.returned) break;
        }
        if (env.returned) return env.ret_value;
        if (b.tail) |t| return self.ctEvalExpr(env, t);
        return .{ .void_ = {} };
    }

    fn ctEvalStmt(self: *Checker, env: *CtEnv, st: *const ast.Stmt) anyerror!void {
        try self.ctTick(env);
        switch (st.*) {
            .let_decl => |x| {
                const init = x.init orelse {
                    try self.ctUnsupported(x.span, "comptime let requires an initializer");
                    return error.CtAbort;
                };
                const v = try self.ctEvalExpr(env, init);
                if (std.meta.activeTag(v) == .void_) {
                    try self.ctUnsupported(x.span, "comptime local cannot be void");
                    return error.CtAbort;
                }
                try self.ctDeclare(env, x.name, .{ .value = v, .mutable = x.is_var });
            },
            .expr_stmt => |x| {
                _ = try self.ctEvalExpr(env, x.expr);
            },
            .assign => |x| try self.ctEvalAssign(env, x),
            .while_stmt => |x| {
                while (true) {
                    try self.ctTick(env);
                    const cond = try self.ctEvalExpr(env, x.cond);
                    const c = try self.ctAsBool(cond, ast.exprSpan(x.cond));
                    if (!c) break;
                    _ = try self.ctEvalBlock(env, x.body);
                    if (env.returned) break;
                }
            },
            .return_stmt => |x| {
                if (env.call_depth == 0) {
                    try self.ctUnsupported(x.span, "return is only supported inside comptime-called functions");
                    return error.CtAbort;
                }
                const v: CtValue = if (x.value) |val| try self.ctEvalExpr(env, val) else .void_;
                env.returned = true;
                env.ret_value = v;
            },
            .block_stmt => |x| {
                _ = try self.ctEvalBlock(env, x.block);
            },
            else => {
                try self.ctUnsupported(ast.stmtSpan(st), "statement");
                return error.CtAbort;
            },
        }
    }

    /// M3-39: `t[i] = v` inside a comptime block — element write into a
    /// compile-time array local (enables loop-generated lookup tables).
    fn ctEvalIndexAssign(self: *Checker, env: *CtEnv, ix: anytype, x: anytype) anyerror!void {
        const base_name = switch (ix.obj.*) {
            .ident => |id| id.name,
            else => {
                try self.ctUnsupported(x.span, "comptime index assignment requires an array local");
                return error.CtAbort;
            },
        };
        const vp = self.ctLookup(env, base_name) orelse {
            try self.ctUnsupported(x.span, "assignment to an unknown comptime local");
            return error.CtAbort;
        };
        if (!vp.mutable) {
            try self.ctUnsupported(x.span, "cannot assign into an immutable comptime local");
            return error.CtAbort;
        }
        const items = switch (vp.value) {
            .array => |a| a,
            else => {
                try self.ctUnsupported(x.span, "comptime index assignment requires an integer array value");
                return error.CtAbort;
            },
        };
        const idx_v = try self.ctEvalExpr(env, ix.index);
        const idx = switch (idx_v) {
            .int => |n| n,
            else => {
                try self.ctUnsupported(x.span, "comptime array index must be an integer");
                return error.CtAbort;
            },
        };
        if (idx < 0 or idx >= @as(i128, @intCast(items.len))) {
            try self.ctUnsupported(x.span, "comptime array index out of bounds");
            return error.CtAbort;
        }
        const rhs = try self.ctEvalExpr(env, x.value);
        var new_v = try self.ctAsInt(rhs, ast.exprSpan(x.value));
        if (x.op != .assign) {
            new_v = try self.ctArith(x.op, items[@intCast(idx)], new_v, x.span);
        }
        items[@intCast(idx)] = new_v;
    }

    fn ctEvalAssign(self: *Checker, env: *CtEnv, x: anytype) anyerror!void {
        if (x.target.* == .index) {
            return self.ctEvalIndexAssign(env, x.target.index, x);
        }
        const name = switch (x.target.*) {
            .ident => |id| id.name,
            else => {
                try self.ctUnsupported(x.span, "assignment target must be a local variable");
                return error.CtAbort;
            },
        };
        const vp = self.ctLookup(env, name) orelse {
            try self.ctUnsupported(x.span, "assignment to an unknown comptime local");
            return error.CtAbort;
        };
        if (!vp.mutable) {
            try self.ctUnsupported(x.span, "cannot assign to an immutable comptime local");
            return error.CtAbort;
        }
        const rhs = try self.ctEvalExpr(env, x.value);
        var new_val = rhs;
        if (x.op != .assign) {
            const old_i = try self.ctAsInt(vp.value, x.span);
            const rhs_i = try self.ctAsInt(rhs, ast.exprSpan(x.value));
            new_val = .{ .int = try self.ctArith(x.op, old_i, rhs_i, x.span) };
        }
        vp.value = new_val;
    }

    /// RFC-0004 M3-33: comptime reflection builtins. Values are integers stored
    /// through the normal comptime-block result path.
    fn ctEvalBuiltin(self: *Checker, env: *CtEnv, e: *const ast.Expr, x: anytype) anyerror!CtValue {
        const raw = x.name;
        const name = if (raw.len > 0 and raw[0] == '@') raw[1..] else raw;
        if (!std.mem.eql(u8, name, "sizeOf") and !std.mem.eql(u8, name, "alignOf") and
            !std.mem.eql(u8, name, "fieldCount") and !std.mem.eql(u8, name, "typeKind") and
            !std.mem.eql(u8, name, "typeName") and !std.mem.eql(u8, name, "fieldName") and
            !std.mem.eql(u8, name, "variantName") and !std.mem.eql(u8, name, "fieldTypeName") and
            !std.mem.eql(u8, name, "fieldTypeKind"))
        {
            try self.ctUnsupported(ast.exprSpan(e), "builtin is not supported in comptime blocks");
            return error.CtAbort;
        }
        const tref = x.type_arg orelse {
            try self.ctUnsupported(ast.exprSpan(e), "comptime reflection builtin requires a type argument");
            return error.CtAbort;
        };
        const t = try self.resolveType(tref, ast.exprSpan(e));
        if (t == types.unknown_type) {
            try self.ctUnsupported(ast.exprSpan(e), "invalid type argument for comptime reflection builtin");
            return error.CtAbort;
        }
        if (std.mem.eql(u8, name, "fieldCount")) {
            const ty = self.ctx.get(t);
            const n: u64 = switch (ty) {
                .named => |tn| blk: {
                    if (self.prog.aggregates.get(tn)) |ai| break :blk ai.fields.len;
                    break :blk {
                        try self.ctUnsupported(ast.exprSpan(e), "@fieldCount requires a struct, union or class type");
                        return error.CtAbort;
                    };
                },
                else => {
                    try self.ctUnsupported(ast.exprSpan(e), "@fieldCount requires a struct, union or class type");
                    return error.CtAbort;
                },
            };
            return .{ .int = @intCast(n) };
        }
        if (std.mem.eql(u8, name, "typeKind")) {
            return .{ .int = @intCast(self.typeKindCode(t)) };
        }
        if (std.mem.eql(u8, name, "typeName")) {
            return .{ .str = try self.alloc.dupe(u8, self.describe(t)) };
        }
        if (std.mem.eql(u8, name, "fieldName") or std.mem.eql(u8, name, "variantName")) {
            const is_field = std.mem.eql(u8, name, "fieldName");
            if (x.args.len != 1) {
                try self.ctUnsupported(ast.exprSpan(e), if (is_field) "@fieldName requires an integer index argument" else "@variantName requires an integer index argument");
                return error.CtAbort;
            }
            const idx_v = try self.ctEvalExpr(env, x.args[0]);
            if (idx_v != .int or idx_v.int < 0) {
                try self.ctUnsupported(ast.exprSpan(e), "reflection index must be a non-negative integer constant");
                return error.CtAbort;
            }
            const idx: usize = @intCast(idx_v.int);
            const ty = self.ctx.get(t);
            switch (ty) {
                .named => |tn| {
                    if (is_field) {
                        if (self.prog.aggregates.get(tn)) |ai| {
                            if (idx >= ai.fields.len) {
                                try self.ctUnsupported(ast.exprSpan(e), "@fieldName index is out of bounds");
                                return error.CtAbort;
                            }
                            return .{ .str = try self.alloc.dupe(u8, ai.fields[idx].name) };
                        }
                        try self.ctUnsupported(ast.exprSpan(e), "@fieldName requires a struct, union or class type");
                        return error.CtAbort;
                    }
                    if (self.prog.enums.get(tn)) |ei| {
                        if (idx >= ei.variants.len) {
                            try self.ctUnsupported(ast.exprSpan(e), "@variantName index is out of bounds");
                            return error.CtAbort;
                        }
                        return .{ .str = try self.alloc.dupe(u8, ei.variants[idx].name) };
                    }
                    try self.ctUnsupported(ast.exprSpan(e), "@variantName requires an enum type");
                    return error.CtAbort;
                },
                else => {
                    try self.ctUnsupported(ast.exprSpan(e), if (is_field) "@fieldName requires a struct, union or class type" else "@variantName requires an enum type");
                    return error.CtAbort;
                },
            }
        }
        if (std.mem.eql(u8, name, "fieldTypeName") or std.mem.eql(u8, name, "fieldTypeKind")) {
            const want_name = std.mem.eql(u8, name, "fieldTypeName");
            if (x.args.len != 1) {
                try self.ctUnsupported(ast.exprSpan(e), if (want_name) "@fieldTypeName requires an integer index argument" else "@fieldTypeKind requires an integer index argument");
                return error.CtAbort;
            }
            const idx_v2 = try self.ctEvalExpr(env, x.args[0]);
            if (idx_v2 != .int or idx_v2.int < 0) {
                try self.ctUnsupported(ast.exprSpan(e), "reflection index must be a non-negative integer constant");
                return error.CtAbort;
            }
            const idx2: usize = @intCast(idx_v2.int);
            const ty2 = self.ctx.get(t);
            const tn2 = switch (ty2) {
                .named => |tn| tn,
                else => {
                    try self.ctUnsupported(ast.exprSpan(e), "field type reflection requires a struct, union or class type");
                    return error.CtAbort;
                },
            };
            const ai2 = self.prog.aggregates.get(tn2) orelse {
                try self.ctUnsupported(ast.exprSpan(e), "field type reflection requires a struct, union or class type");
                return error.CtAbort;
            };
            if (idx2 >= ai2.fields.len) {
                try self.ctUnsupported(ast.exprSpan(e), "field type reflection index is out of bounds");
                return error.CtAbort;
            }
            const ftid = ai2.fields[idx2].ty;
            if (ftid == types.unknown_type) {
                try self.ctUnsupported(ast.exprSpan(e), "field type could not be resolved");
                return error.CtAbort;
            }
            if (want_name) {
                return .{ .str = try self.alloc.dupe(u8, self.describe(ftid)) };
            }
            return .{ .int = @intCast(self.typeKindCode(ftid)) };
        }
        const layout = self.typeLayout(t, 0) orelse {
            try self.ctUnsupported(ast.exprSpan(e), "type layout is not supported (void/optional/error-union/interface/unknown)");
            return error.CtAbort;
        };
        const v: u64 = if (std.mem.eql(u8, name, "sizeOf")) layout.size else layout.alignment;
        return .{ .int = @intCast(v) };
    }

    fn ctIsScalarType(self: *Checker, t: TypeId) bool {
        return switch (self.ctx.get(t)) {
            .int, .bool_, .char_ => true,
            else => false,
        };
    }

    fn ctCoerceScalar(self: *Checker, v: CtValue, t: TypeId, span: Span, what: []const u8) anyerror!CtValue {
        switch (self.ctx.get(t)) {
            .bool_ => {
                if (v == .boolean) return v;
                try self.ctUnsupported(span, what);
                return error.CtAbort;
            },
            .char_ => {
                if (v == .int and v.int >= 0 and v.int <= 255) return v;
                try self.ctUnsupported(span, what);
                return error.CtAbort;
            },
            .int => {
                if (v == .int and self.ctIntFits(t, v.int)) return v;
                try self.ctUnsupported(span, what);
                return error.CtAbort;
            },
            else => {
                try self.ctUnsupported(span, what);
                return error.CtAbort;
            },
        }
    }

    /// RFC-0004 M3-20: evaluate a call to a non-generic user function inside a
    /// comptime block (pure scalar subset: params/return int/bool/char and a
    /// body using only the supported statements/expressions, recursion allowed).
    fn ctEvalCall(self: *Checker, env: *CtEnv, call_expr: *const ast.Expr, x: anytype) anyerror!CtValue {
        const name = switch (x.callee.*) {
            .ident => |id| id.name,
            else => {
                try self.ctUnsupported(ast.exprSpan(call_expr), "only direct calls to non-generic user functions are supported at comptime");
                return error.CtAbort;
            },
        };
        if (self.generic_fns.get(name) != null) {
            try self.ctUnsupported(ast.exprSpan(call_expr), "generic functions cannot be called at comptime (M4)");
            return error.CtAbort;
        }
        const decl = self.fn_decls.get(name) orelse {
            if (self.lookupSymbol(name) != null) {
                try self.ctUnsupported(ast.exprSpan(call_expr), "calling function values is not supported at comptime");
            } else {
                try self.ctUnsupported(ast.exprSpan(call_expr), "undefined function called at comptime");
            }
            return error.CtAbort;
        };
        if (decl.is_extern or decl.body == null) {
            try self.ctUnsupported(decl.span, "extern/body-less functions are not comptime-evaluable");
            return error.CtAbort;
        }
        if (decl.generics.len > 0) {
            try self.ctUnsupported(decl.span, "generic functions cannot be called at comptime (M4)");
            return error.CtAbort;
        }
        if (env.call_depth >= comptime_call_depth_limit) {
            try self.ctUnsupported(ast.exprSpan(call_expr), "comptime call depth exceeded (limit 64)");
            return error.CtAbort;
        }
        if (x.args.len != decl.params.len) {
            try self.ctUnsupported(ast.exprSpan(call_expr), "comptime function argument count mismatch");
            return error.CtAbort;
        }
        // Validate parameter/return types are comptime scalars.
        const param_tys = try self.alloc.alloc(TypeId, decl.params.len);
        for (decl.params, 0..) |p, i| {
            if (p.is_self) {
                try self.ctUnsupported(p.span, "methods are not comptime-callable");
                return error.CtAbort;
            }
            const pt = try self.resolveType(p.ty, p.span);
            if (!self.ctIsScalarType(pt)) {
                try self.ctUnsupported(p.span, "parameter type is not a comptime scalar (int/bool/char)");
                return error.CtAbort;
            }
            param_tys[i] = pt;
        }
        const ret_ty: TypeId = if (decl.ret) |r| try self.resolveType(r, decl.span) else self.t_void;
        if (tagOf(self.ctx.get(ret_ty)) != .void and !self.ctIsScalarType(ret_ty)) {
            try self.ctUnsupported(decl.span, "return type is not a comptime scalar (int/bool/char) or void");
            return error.CtAbort;
        }
        var arg_vals = try self.alloc.alloc(CtValue, x.args.len);
        for (x.args, 0..) |arg, i| {
            const v = try self.ctEvalExpr(env, arg);
            arg_vals[i] = try self.ctCoerceScalar(v, param_tys[i], ast.exprSpan(arg), "comptime call argument type mismatch");
        }

        env.call_depth += 1;
        defer env.call_depth -= 1;
        const saved_returned = env.returned;
        const saved_ret = env.ret_value;
        env.returned = false;
        env.ret_value = .void_;
        defer {
            env.returned = saved_returned;
            env.ret_value = saved_ret;
        }
        try self.ctPushScope(env);
        defer self.ctPopScope(env);
        for (decl.params, 0..) |p, i| {
            const pname = if (p.name.len == 0) "arg" else p.name;
            try self.ctDeclare(env, pname, .{ .value = arg_vals[i], .mutable = p.is_mut });
        }
        const body_val = try self.ctEvalBlock(env, decl.body.?);
        const result = if (env.returned) env.ret_value else body_val;
        if (tagOf(self.ctx.get(ret_ty)) == .void) return .{ .void_ = {} };
        return try self.ctCoerceScalar(result, ret_ty, ast.exprSpan(call_expr), "comptime function return type mismatch");
    }

    fn ctArith(self: *Checker, op: ast.AssignOp, a: i128, b: i128, span: Span) anyerror!i128 {
        switch (op) {
            .add => return self.ctCheckedAdd(a, b, span),
            .sub => return self.ctCheckedSub(a, b, span),
            .mul => return self.ctCheckedMul(a, b, span),
            .div => {
                if (b == 0) {
                    try self.ctUnsupported(span, "division by zero");
                    return error.CtAbort;
                }
                return @divTrunc(a, b);
            },
            .mod => {
                if (b == 0) {
                    try self.ctUnsupported(span, "division by zero");
                    return error.CtAbort;
                }
                return @rem(a, b);
            },
            else => {
                try self.ctUnsupported(span, "compound assignment operator");
                return error.CtAbort;
            },
        }
    }

    fn ctCheckedAdd(self: *Checker, a: i128, b: i128, span: Span) anyerror!i128 {
        const r = @addWithOverflow(a, b);
        if (r[1] != 0) {
            try self.ctUnsupported(span, "integer overflow");
            return error.CtAbort;
        }
        return r[0];
    }

    fn ctCheckedSub(self: *Checker, a: i128, b: i128, span: Span) anyerror!i128 {
        const r = @subWithOverflow(a, b);
        if (r[1] != 0) {
            try self.ctUnsupported(span, "integer overflow");
            return error.CtAbort;
        }
        return r[0];
    }

    fn ctCheckedMul(self: *Checker, a: i128, b: i128, span: Span) anyerror!i128 {
        const r = @mulWithOverflow(a, b);
        if (r[1] != 0) {
            try self.ctUnsupported(span, "integer overflow");
            return error.CtAbort;
        }
        return r[0];
    }

    fn ctEvalExpr(self: *Checker, env: *CtEnv, e: *const ast.Expr) anyerror!CtValue {
        try self.ctTick(env);
        switch (e.*) {
            .int_lit => |x| {
                const raw = x.text;
                var buf: [128]u8 = undefined;
                if (raw.len > buf.len) {
                    try self.ctUnsupported(ast.exprSpan(e), "integer literal too long");
                    return error.CtAbort;
                }
                var n: usize = 0;
                for (raw) |ch| {
                    if (ch == '_') continue;
                    buf[n] = ch;
                    n += 1;
                }
                const v = std.fmt.parseInt(i128, buf[0..n], 0) catch {
                    try self.ctUnsupported(ast.exprSpan(e), "integer literal out of range");
                    return error.CtAbort;
                };
                return .{ .int = v };
            },
            .bool_lit => |x| return .{ .boolean = x.value },
            .char_lit => |x| return .{ .int = @intCast(x.value) },
            .ident => |x| {
                if (self.ctLookup(env, x.name)) |vp| return vp.value;
                // RFC-0004 M3-19: fall back to module-level scalar `const`s that
                // were already checked (source-order "already defined" policy).
                if (self.const_scalars.get(x.name)) |cv| return cv;
                if (self.lookupSymbol(x.name) != null) {
                    try self.ctUnsupported(x.span, "comptime cannot reference runtime locals or function parameters");
                    return error.CtAbort;
                }
                if (self.const_decls.contains(x.name)) {
                    try self.ctUnsupported(x.span, "outer const is not a compile-time scalar, or is declared later (only previously defined consts are visible)");
                    return error.CtAbort;
                }
                try self.ctUnsupported(x.span, "undefined comptime identifier");
                return error.CtAbort;
            },
            .unary => |x| {
                const v = try self.ctEvalExpr(env, x.operand);
                switch (x.op) {
                    .neg => return .{ .int = -(try self.ctAsInt(v, x.span)) },
                    .not => return .{ .boolean = !(try self.ctAsBool(v, x.span)) },
                    .bit_not => return .{ .int = ~(try self.ctAsInt(v, x.span)) },
                    else => {
                        try self.ctUnsupported(x.span, "unary operator");
                        return error.CtAbort;
                    },
                }
            },
            .binary => |x| {
                if (x.op == .and_) {
                    const l = try self.ctAsBool(try self.ctEvalExpr(env, x.lhs), ast.exprSpan(x.lhs));
                    if (!l) return .{ .boolean = false };
                    return .{ .boolean = try self.ctAsBool(try self.ctEvalExpr(env, x.rhs), ast.exprSpan(x.rhs)) };
                }
                if (x.op == .or_) {
                    const l = try self.ctAsBool(try self.ctEvalExpr(env, x.lhs), ast.exprSpan(x.lhs));
                    if (l) return .{ .boolean = true };
                    return .{ .boolean = try self.ctAsBool(try self.ctEvalExpr(env, x.rhs), ast.exprSpan(x.rhs)) };
                }
                const lv = try self.ctEvalExpr(env, x.lhs);
                const rv = try self.ctEvalExpr(env, x.rhs);
                switch (x.op) {
                    .add => return .{ .int = try self.ctCheckedAdd(try self.ctAsInt(lv, x.span), try self.ctAsInt(rv, x.span), x.span) },
                    .sub => return .{ .int = try self.ctCheckedSub(try self.ctAsInt(lv, x.span), try self.ctAsInt(rv, x.span), x.span) },
                    .mul => return .{ .int = try self.ctCheckedMul(try self.ctAsInt(lv, x.span), try self.ctAsInt(rv, x.span), x.span) },
                    .div => {
                        const b = try self.ctAsInt(rv, x.span);
                        if (b == 0) {
                            try self.ctUnsupported(x.span, "division by zero");
                            return error.CtAbort;
                        }
                        return .{ .int = @divTrunc(try self.ctAsInt(lv, x.span), b) };
                    },
                    .mod => {
                        const b = try self.ctAsInt(rv, x.span);
                        if (b == 0) {
                            try self.ctUnsupported(x.span, "division by zero");
                            return error.CtAbort;
                        }
                        return .{ .int = @rem(try self.ctAsInt(lv, x.span), b) };
                    },
                    .eq, .ne => {
                        if (std.meta.activeTag(lv) == .boolean and std.meta.activeTag(rv) == .boolean) {
                            const eq = lv.boolean == rv.boolean;
                            return .{ .boolean = if (x.op == .eq) eq else !eq };
                        }
                        const eq = (try self.ctAsInt(lv, x.span)) == (try self.ctAsInt(rv, x.span));
                        return .{ .boolean = if (x.op == .eq) eq else !eq };
                    },
                    .lt, .le, .gt, .ge => {
                        const a = try self.ctAsInt(lv, x.span);
                        const b = try self.ctAsInt(rv, x.span);
                        return .{ .boolean = switch (x.op) {
                            .lt => a < b,
                            .le => a <= b,
                            .gt => a > b,
                            .ge => a >= b,
                            else => unreachable,
                        } };
                    },
                    .bit_and => return .{ .int = (try self.ctAsInt(lv, x.span)) & (try self.ctAsInt(rv, x.span)) },
                    .bit_or => return .{ .int = (try self.ctAsInt(lv, x.span)) | (try self.ctAsInt(rv, x.span)) },
                    .bit_xor => return .{ .int = (try self.ctAsInt(lv, x.span)) ^ (try self.ctAsInt(rv, x.span)) },
                    .shl => {
                        const b = try self.ctAsInt(rv, x.span);
                        if (b < 0 or b > 126) {
                            try self.ctUnsupported(x.span, "shift amount out of range");
                            return error.CtAbort;
                        }
                        return .{ .int = @as(i128, try self.ctAsInt(lv, x.span)) << @intCast(b) };
                    },
                    .shr => {
                        const b = try self.ctAsInt(rv, x.span);
                        if (b < 0 or b > 126) {
                            try self.ctUnsupported(x.span, "shift amount out of range");
                            return error.CtAbort;
                        }
                        return .{ .int = @as(i128, try self.ctAsInt(lv, x.span)) >> @intCast(b) };
                    },
                    else => {
                        try self.ctUnsupported(x.span, "binary operator");
                        return error.CtAbort;
                    },
                }
            },
            .if_expr => |x| {
                for (x.branches) |br| {
                    if (br.capture != null) {
                        try self.ctUnsupported(br.then.span, "if capture pattern");
                        return error.CtAbort;
                    }
                    const cond = try self.ctEvalExpr(env, br.cond);
                    if (try self.ctAsBool(cond, ast.exprSpan(br.cond))) {
                        return self.ctEvalBlock(env, br.then);
                    }
                }
                if (x.else_block) |eb| return self.ctEvalBlock(env, eb);
                return .{ .void_ = {} };
            },
            .block => |b| return self.ctEvalBlock(env, b),
            .array_lit => |x| {
                if (x.elems.len == 0 or x.elems.len > 64) {
                    try self.ctUnsupported(ast.exprSpan(e), "comptime array literal length must be 1..64");
                    return error.CtAbort;
                }
                var items = try self.alloc.alloc(i128, x.elems.len);
                for (x.elems, 0..) |elem, i| {
                    const v = try self.ctEvalExpr(env, elem);
                    items[i] = switch (v) {
                        .int => |n| n,
                        else => {
                            try self.ctUnsupported(ast.exprSpan(elem), "comptime array elements must be integer scalars");
                            return error.CtAbort;
                        },
                    };
                }
                return .{ .array = items };
            },
            .index => |x| {
                const obj = try self.ctEvalExpr(env, x.obj);
                const items = switch (obj) {
                    .array => |items| items,
                    else => {
                        try self.ctUnsupported(x.span, "comptime index requires an integer array value");
                        return error.CtAbort;
                    },
                };
                const idx_v = try self.ctEvalExpr(env, x.index);
                const idx = switch (idx_v) {
                    .int => |n| n,
                    else => {
                        try self.ctUnsupported(x.span, "comptime array index must be an integer");
                        return error.CtAbort;
                    },
                };
                if (idx < 0 or idx >= @as(i128, @intCast(items.len))) {
                    try self.ctUnsupported(x.span, "comptime array index out of bounds");
                    return error.CtAbort;
                }
                return .{ .int = items[@intCast(idx)] };
            },
            .call => |x| return self.ctEvalCall(env, e, x),
            .builtin => |x| return self.ctEvalBuiltin(env, e, x),
            .comptime_block => |cb| {
                _ = cb;
                try self.ctUnsupported(ast.exprSpan(e), "nested comptime block");
                return error.CtAbort;
            },
            else => {
                try self.ctUnsupported(ast.exprSpan(e), @tagName(std.meta.activeTag(e.*)));
                return error.CtAbort;
            },
        }
    }

    fn errorLitType(self: *Checker, name: []const u8, expected: ?TypeId, span: Span) !TypeId {
        _ = try self.registerError(name);
        if (expected) |exp| {
            const t = self.ctx.get(exp);
            const tag = tagOf(t);
            if (tag == .error_union or self.isErrorType(exp)) return exp;
            // An error value is only meaningful in a fallible context.
            try self.errf("E0601", span, "error value 'error.{s}' cannot be used as '{s}'; return it from a fallible function or handle it with `catch`", .{ name, self.describe(exp) });
            return exp;
        }
        return self.errorUnionUnknown();
    }

    fn intLitType(self: *Checker, lit: anytype, expected: ?TypeId) !TypeId {
        _ = lit;
        if (self.valueExpected(expected)) |exp| {
            if (tagOf(self.ctx.get(exp)) == .int) return exp;
        }
        return self.t_comptime_int;
    }

    fn floatLitType(self: *Checker, lit: anytype, expected: ?TypeId) !TypeId {
        _ = lit;
        if (self.valueExpected(expected)) |exp| {
            if (tagOf(self.ctx.get(exp)) == .float) return exp;
        }
        return self.t_comptime_float;
    }

    fn exprIdent(self: *Checker, x: anytype) !TypeId {
        if (self.lookupSymbol(x.name)) |sym| {
            try self.useSymbol(sym, x.span, false);
            return sym.ty;
        }
        if (self.prog.consts.get(x.name)) |ci| return ci.ty;
        if (self.generic_fns.get(x.name)) |decl| {
            try self.errf("E0500", x.span, "generic function '{s}' cannot be used as a value (function values are M3); call it with concrete arguments", .{decl.name});
            return types.unknown_type;
        }
        if (self.fn_decls.get(x.name)) |decl| {
            if (self.prog.fn_sigs.get(decl.name)) |sig| return self.funcTypeOfSig(sig);
        }
        if (self.imports.get(x.name)) |module| {
            try self.errf("E0201", x.span, "module alias '{s}' (module '{s}') cannot be used as a value; access a symbol like `{s}.name`", .{ x.name, module, x.name });
            return types.unknown_type;
        }
        try self.errf("E0201", x.span, "undefined symbol '{s}'", .{x.name});
        return types.unknown_type;
    }

    fn exprSelfRef(self: *Checker, e: *ast.Expr) !TypeId {
        const sym = self.lookupSymbol("self") orelse {
            try self.errf("E0201", spanOfExpr(e), "'self' used outside a method", .{});
            return types.unknown_type;
        };
        try self.useSymbol(sym, spanOfExpr(e), false);
        return sym.ty;
    }

    fn exprField(self: *Checker, e: *ast.Expr, x: anytype) !TypeId {
        // `io.symbol` module-qualified access (only when the qualifier is an import alias).
        if (importAliasOfExpr(x.obj)) |alias| {
            if (self.imports.get(alias)) |module| {
                return self.moduleMemberType(alias, module, x.name, x.span);
            }
        }
        var obj_ty = try self.checkExpr(x.obj, null);
        if (try self.autoPropagated(x.obj, obj_ty)) |inner| obj_ty = inner;
        const obj_tag = tagOf(self.ctx.get(obj_ty));
        if (obj_tag == .error_union) {
            try self.errf("E0601", x.span, "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(obj_ty)});
            return types.unknown_type;
        }
        if (obj_tag == .optional) {
            try self.errf("E0401", x.span, "cannot access field '{s}' on optional '{s}'; handle the optional first", .{ x.name, self.describe(obj_ty) });
            return types.unknown_type;
        }
        if (self.dynInterfaceOf(obj_ty)) |iface_name| {
            const mdecl = self.interfaceMethodDecl(iface_name, x.name) orelse {
                try self.errf("E0203", x.span, "interface '{s}' has no method '{s}'; a `dyn` value only exposes interface methods", .{ iface_name, x.name });
                return types.unknown_type;
            };
            if (mdecl.generics.len > 0) {
                try self.errf("E0706", x.span, "interface method '{s}' has its own type parameters and cannot be used through `dyn`", .{x.name});
                return types.unknown_type;
            }
            const sig = try self.buildDynMethodSig(iface_name, obj_ty, mdecl);
            const ft = try self.funcTypeOfSig(sig);
            try self.prog.setTypeOf(e, ft);
            return ft;
        }
        if (self.fieldTypeOf(obj_ty, x.name)) |ft| {
            try self.prog.setTypeOf(e, ft);
            return ft;
        }
        if (self.findMethodDecl(obj_ty, x.name)) |mdecl| {
            if (mdecl.generics.len > 0) {
                try self.errf("E0500", x.span, "generic method '{s}' cannot be used as a value (function values are M3); call it directly", .{x.name});
                return types.unknown_type;
            }
            const self_ty = try self.methodSelfTypeId(obj_ty);
            const key = try self.methodKey(self.aggregateNameOf(obj_ty).?, mdecl);
            const sig = self.prog.fn_sigs.get(key) orelse try self.buildFnSigFor(mdecl, key, self_ty, null, &.{});
            if (!self.prog.fn_sigs.contains(key)) try self.prog.fn_sigs.put(key, sig);
            const ft = try self.funcTypeOfSig(sig);
            try self.prog.setTypeOf(e, ft);
            return ft;
        }
        if (self.aggregateNameOf(obj_ty) != null) {
            try self.errf("E0203", x.span, "no field or method '{s}' on type '{s}'", .{ x.name, self.describe(obj_ty) });
        } else {
            try self.errf("E0203", x.span, "type '{s}' has no field '{s}'", .{ self.describe(obj_ty), x.name });
        }
        return types.unknown_type;
    }

    fn moduleMemberType(self: *Checker, alias: []const u8, module: []const u8, name: []const u8, span: Span) !TypeId {
        if (self.prog.consts.get(name)) |ci| {
            try self.checkExternalVisibility(name, span, module);
            return ci.ty;
        }
        if (self.generic_fns.get(name)) |decl| {
            try self.checkExternalVisibility(name, span, module);
            try self.errf("E0500", span, "generic function '{s}' cannot be used as a value (function values are M3); call it with concrete arguments", .{decl.name});
            return types.unknown_type;
        }
        if (self.fn_decls.get(name)) |decl| {
            try self.checkExternalVisibility(name, span, module);
            if (self.prog.fn_sigs.get(decl.name)) |sig| return self.funcTypeOfSig(sig);
        }
        try self.errf("E0201", span, "unknown symbol '{s}.{s}' (module '{s}')", .{ alias, name, module });
        return types.unknown_type;
    }

    fn exprIndex(self: *Checker, x: anytype) !TypeId {
        var obj_ty = try self.checkExpr(x.obj, null);
        if (try self.autoPropagated(x.obj, obj_ty)) |inner| obj_ty = inner;
        if (tagOf(self.ctx.get(obj_ty)) == .error_union) {
            try self.errf("E0601", x.span, "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(obj_ty)});
            return types.unknown_type;
        }
        const tag = tagOf(self.ctx.get(obj_ty));
        if (tag == .many_ptr) {
            _ = try self.requireUnsafe(x.span, "indexing a many-item pointer");
        }
        if (tag == .optional) {
            try self.errf("E0401", x.span, "cannot index optional '{s}'; handle the optional first", .{self.describe(obj_ty)});
            return types.unknown_type;
        }
        const elem = self.elementTypeOf(obj_ty) orelse {
            try self.errf("E0202", x.span, "cannot index a value of type '{s}'", .{self.describe(obj_ty)});
            return types.unknown_type;
        };
        _ = try self.checkExprExpected(x.index, self.t_usize);
        return elem;
    }

    fn exprSlice(self: *Checker, x: anytype) !TypeId {
        var obj_ty = try self.checkExpr(x.obj, null);
        if (try self.autoPropagated(x.obj, obj_ty)) |inner| obj_ty = inner;
        if (tagOf(self.ctx.get(obj_ty)) == .error_union) {
            try self.errf("E0601", x.span, "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(obj_ty)});
            return types.unknown_type;
        }
        const tag = tagOf(self.ctx.get(obj_ty));
        if (tag == .many_ptr) _ = try self.requireUnsafe(x.span, "slicing a many-item pointer");
        if (tag == .str) {
            if (x.start) |s| _ = try self.checkExprExpected(s, self.t_usize);
            if (x.end) |en| _ = try self.checkExprExpected(en, self.t_usize);
            return self.t_str;
        }
        if (tag == .slice) {
            if (x.start) |s| _ = try self.checkExprExpected(s, self.t_usize);
            if (x.end) |en| _ = try self.checkExprExpected(en, self.t_usize);
            return obj_ty;
        }
        if (tag == .array) {
            if (x.start) |s| _ = try self.checkExprExpected(s, self.t_usize);
            if (x.end) |en| _ = try self.checkExprExpected(en, self.t_usize);
            return self.ctx.add(.{ .slice = self.ctx.get(obj_ty).array.elem });
        }
        try self.errf("E0202", x.span, "cannot slice a value of type '{s}'", .{self.describe(obj_ty)});
        return types.unknown_type;
    }

    // -- divergence analysis (structural; used for "never" expression typing) --

    fn exprDiverges(self: *Checker, e: *ast.Expr) bool {
        return switch (e.*) {
            .block => |b| self.blockDiverges(b),
            .unsafe_block => |x| self.blockDiverges(x.block),
            .scope_block => |x| self.blockDiverges(x.body),
            .if_expr => |x| blk: {
                const eb = x.else_block orelse break :blk false;
                for (x.branches) |br| {
                    if (!self.blockDiverges(br.then)) break :blk false;
                }
                break :blk self.blockDiverges(eb);
            },
            .match_expr => |x| blk: {
                if (x.arms.len == 0) break :blk false;
                for (x.arms) |arm| {
                    if (!self.blockDiverges(arm.body)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    fn blockDiverges(self: *Checker, b: *ast.Block) bool {
        if (b.tail != null) return false;
        if (b.stmts.len == 0) return false;
        return self.stmtDiverges(b.stmts[b.stmts.len - 1]);
    }

    fn stmtDiverges(self: *Checker, st: *const ast.Stmt) bool {
        return switch (st.*) {
            .return_stmt, .break_stmt, .continue_stmt => true,
            .block_stmt => |x| self.blockDiverges(x.block),
            .expr_stmt => |x| self.exprDiverges(x.expr),
            else => false,
        };
    }

    // -- calls --------------------------------------------------------------

    fn exprCall(self: *Checker, e: *ast.Expr, call: anytype, expected: ?TypeId) !TypeId {
        // RFC-0003 M3-11: `error.X(expr)` is represented as a call with the
        // `error.X` identifier as callee.
        if (self.errorLitOf(call.callee)) |name| {
            return self.errorPayloadCallType(call, name, expected, ast.exprSpan(e));
        }
        const ret = switch (call.callee.*) {
            .ident => |id| blk: {
                if (self.lookupSymbol(id.name)) |sym| break :blk try self.callViaValue(call, sym.ty);
                break :blk try self.callGlobal(call, id.name, null, e);
            },
            .field => |fld| blk: {
                if (importAliasOfExpr(fld.obj)) |alias| {
                    if (self.imports.get(alias)) |module| break :blk try self.callGlobal(call, fld.name, module, e);
                }
                break :blk try self.callFieldOrMethod(call, fld, e);
            },
            else => blk: {
                const callee_ty = try self.checkExpr(call.callee, null);
                break :blk try self.callViaValue(call, callee_ty);
            },
        };
        // Remember which declaration a call resolves to; RFC-0002 uses this to
        // derive the call's concrete error set for propagation/exhaustiveness.
        if (self.calleeDeclOf(call.callee)) |decl| try self.call_decls.put(e, decl);
        return ret;
    }

    fn calleeDeclOf(self: *Checker, callee: *const ast.Expr) ?*const ast.FnDecl {
        switch (callee.*) {
            .ident => |id| {
                if (self.lookupSymbol(id.name) != null) return null; // function-typed local
                if (self.generic_fns.get(id.name)) |d| return d;
                return self.fn_decls.get(id.name);
            },
            .field => |fld| {
                if (importAliasOfExpr(fld.obj)) |alias| {
                    if (self.imports.get(alias) != null) {
                        if (self.generic_fns.get(fld.name)) |d| return d;
                        return self.fn_decls.get(fld.name);
                    }
                }
                const base_ty = self.prog.typeOf(fld.obj);
                if (base_ty != types.unknown_type) return self.findMethodDecl(base_ty, fld.name);
                return null;
            },
            else => return null,
        }
    }

    fn callGlobal(self: *Checker, call: anytype, name: []const u8, module: ?[]const u8, call_expr: *const ast.Expr) !TypeId {
        if (module) |m| try self.checkExternalVisibility(name, ast.exprSpan(call.callee), m);
        if (self.generic_fns.get(name)) |decl| {
            return self.callGeneric(call, decl, call_expr);
        }
        if (self.fn_decls.get(name)) |decl| {
            if (call.type_args.len > 0) {
                try self.errf("E0500", ast.exprSpan(call.callee), "function '{s}' is not generic and does not take type arguments", .{name});
            }
            const sig = self.prog.fn_sigs.get(decl.name) orelse blk: {
                const s = try self.buildFnSigFor(decl, decl.name, null, null, &.{});
                try self.prog.fn_sigs.put(decl.name, s);
                break :blk s;
            };
            const ret = try self.checkArgsAgainstSig(call, sig, decl.name);
            try self.setCalleeFuncType(call.callee, sig);
            return ret;
        }
        try self.errf("E0201", ast.exprSpan(call.callee), "unknown function '{s}'", .{name});
        if (module) |m| {
            try self.diags.noteHere(ast.exprSpan(call.callee), "module '{s}' is imported but no matching symbol was found", .{m});
        }
        for (call.args) |a| _ = try self.checkExpr(a, null);
        return types.unknown_type;
    }

    fn callViaValue(self: *Checker, call: anytype, callee_ty: TypeId) !TypeId {
        if (tagOf(self.ctx.get(callee_ty)) == .func) {
            const f = self.ctx.get(callee_ty).func;
            if (call.args.len != f.params.len) {
                try self.errf("E0202", call.span, "expected {d} argument(s), found {d}", .{ f.params.len, call.args.len });
            }
            const n = @min(call.args.len, f.params.len);
            var i: usize = 0;
            while (i < n) : (i += 1) {
                _ = try self.checkExprExpected(call.args[i], f.params[i]);
                try self.consumeValue(call.args[i], f.params[i], ast.exprSpan(call.args[i]));
            }
            var j = n;
            while (j < call.args.len) : (j += 1) _ = try self.checkExpr(call.args[j], null);
            return f.ret;
        }
        try self.errf("E0202", call.span, "expression of type '{s}' is not callable", .{self.describe(callee_ty)});
        for (call.args) |a| _ = try self.checkExpr(a, null);
        return types.unknown_type;
    }

    fn setCalleeFuncType(self: *Checker, callee: *ast.Expr, sig: types.FnSig) !void {
        const ft = try self.funcTypeOfSig(sig);
        try self.prog.setTypeOf(callee, ft);
    }

    fn checkArgsAgainstSig(self: *Checker, call: anytype, sig: types.FnSig, fn_name: []const u8) !TypeId {
        var first: usize = 0;
        if (sig.params.len > 0) {
            if (sig.decl.params.len > 0 and sig.decl.params[0].is_self) first = 1;
        }
        const want = sig.params.len - first;
        if (call.args.len != want) {
            try self.errf("E0202", call.span, "function '{s}' expects {d} argument(s) of type ({s}), found {d}", .{
                fn_name,
                want,
                try self.paramListString(sig, first),
                call.args.len,
            });
        }
        const n = @min(call.args.len, want);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const pi = sig.params[first + i];
            const arg = call.args[i];
            const at = try self.checkExpr(arg, pi.ty);
            _ = try self.expectValue(arg, at, pi.ty, ast.exprSpan(arg));
            if (pi.mutable) {
                try self.requireMutableArg(arg, fn_name, i);
            }
            try self.consumeValue(arg, pi.ty, ast.exprSpan(arg));
        }
        var j = n;
        while (j < call.args.len) : (j += 1) _ = try self.checkExpr(call.args[j], null);
        return sig.ret;
    }

    fn paramListString(self: *Checker, sig: types.FnSig, first: usize) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        defer out.deinit();
        var i = first;
        while (i < sig.params.len) : (i += 1) {
            if (i > first) try out.appendSlice(", ");
            try out.appendSlice(self.describe(sig.params[i].ty));
        }
        return self.alloc.dupe(u8, out.items);
    }

    fn requireMutableArg(self: *Checker, arg: *ast.Expr, fn_name: []const u8, index: usize) !void {
        const lv = try self.analyzeLValue(arg);
        if (!lv.valid or !lv.mutable) {
            try self.errf("E0303", ast.exprSpan(arg), "argument {d} of '{s}' is declared `mut` and requires a mutable lvalue", .{ index + 1, fn_name });
            return;
        }
        if (lv.root) |root| {
            try self.recordBorrow(root, true, ast.exprSpan(arg), false);
        }
    }

    fn callFieldOrMethod(self: *Checker, call: anytype, fld: anytype, call_expr: *const ast.Expr) !TypeId {
        var base_ty = try self.checkExpr(fld.obj, null);
        if (try self.autoPropagated(fld.obj, base_ty)) |inner| base_ty = inner;
        // RFC-0006: receiver statically typed `dyn Interface` -> vtable call.
        if (self.dynInterfaceOf(base_ty)) |iface_name| {
            return self.callDynMethod(call, fld, base_ty, iface_name);
        }
        if (self.findMethodDecl(base_ty, fld.name)) |mdecl| {
            return self.callMethod(call, fld, base_ty, mdecl, call_expr);
        }
        const field_ty = self.fieldTypeOf(base_ty, fld.name) orelse {
            if (self.aggregateNameOf(base_ty) != null) {
                try self.errf("E0203", fld.span, "no field or method '{s}' on type '{s}'", .{ fld.name, self.describe(base_ty) });
            } else {
                try self.errf("E0203", fld.span, "type '{s}' has no member '{s}'", .{ self.describe(base_ty), fld.name });
            }
            for (call.args) |a| _ = try self.checkExpr(a, null);
            return types.unknown_type;
        };
        try self.prog.setTypeOf(call.callee, field_ty);
        if (tagOf(self.ctx.get(field_ty)) == .func) {
            const f = self.ctx.get(field_ty).func;
            if (call.args.len != f.params.len) {
                try self.errf("E0202", fld.span, "expected {d} argument(s), found {d}", .{ f.params.len, call.args.len });
            }
            const n = @min(call.args.len, f.params.len);
            var i: usize = 0;
            while (i < n) : (i += 1) {
                _ = try self.checkExprExpected(call.args[i], f.params[i]);
                try self.consumeValue(call.args[i], f.params[i], ast.exprSpan(call.args[i]));
            }
            var j = n;
            while (j < call.args.len) : (j += 1) _ = try self.checkExpr(call.args[j], null);
            return f.ret;
        }
        try self.errf("E0202", fld.span, "field '{s}' of type '{s}' is not callable", .{ fld.name, self.describe(field_ty) });
        for (call.args) |a| _ = try self.checkExpr(a, null);
        return types.unknown_type;
    }

    fn callMethod(self: *Checker, call: anytype, fld: anytype, base_ty: TypeId, mdecl: *const ast.FnDecl, call_expr: *const ast.Expr) !TypeId {
        if (mdecl.generics.len > 0) {
            return self.callGenericMethod(call, fld, base_ty, mdecl, call_expr);
        }
        if (call.type_args.len > 0) {
            try self.errf("E0500", fld.span, "method '{s}' is not generic and does not take type arguments", .{mdecl.name});
        }
        const agg_name = self.aggregateNameOf(base_ty) orelse {
            try self.errf("E0202", fld.span, "type '{s}' has no methods", .{self.describe(base_ty)});
            return types.unknown_type;
        };
        const self_ty = try self.ctx.add(.{ .named = agg_name });
        const key = try self.methodKey(agg_name, mdecl);
        const sig = self.prog.fn_sigs.get(key) orelse try self.buildFnSigFor(mdecl, key, self_ty, null, &.{});
        if (!self.prog.fn_sigs.contains(key)) try self.prog.fn_sigs.put(key, sig);
        if (sig.params.len == 0) {
            try self.errf("E0202", fld.span, "method '{s}' has no receiver parameter", .{mdecl.name});
            return types.unknown_type;
        }
        const self_param_ty = sig.params[0].ty;
        const ptr_mut = self.pointerMutability(self_param_ty);
        if (ptr_mut) |want_mut| {
            if (want_mut) {
                const lv = try self.analyzeLValue(fld.obj);
                if (!lv.valid or !lv.mutable) {
                    try self.errf("E0303", fld.span, "cannot call method '{s}' on an immutable value; the receiver is `&mut {s}`", .{ mdecl.name, self.describe(self_ty) });
                }
            }
            if (self.rootSymbolOf(fld.obj)) |root| {
                try self.recordBorrow(root, want_mut, fld.span, false);
            }
        } else if (!self.isCopyType(base_ty)) {
            try self.consumeValue(fld.obj, base_ty, fld.span);
        }
        const ret = try self.checkArgsAgainstSig(call, sig, mdecl.name);
        try self.setCalleeFuncType(call.callee, sig);
        return ret;
    }

    fn callGeneric(self: *Checker, call: anytype, decl: *const ast.FnDecl, call_expr: *const ast.Expr) !TypeId {
        if (call.args.len != decl.params.len) {
            try self.errf("E0202", call.span, "function '{s}' expects {d} argument(s), found {d}", .{ decl.name, decl.params.len, call.args.len });
        }
        var arg_tys = std.ArrayList(TypeId).init(self.alloc);
        defer arg_tys.deinit();
        for (call.args) |a| try arg_tys.append(try self.checkExpr(a, null));

        var type_subst = std.StringHashMap(TypeId).init(self.alloc);
        defer type_subst.deinit();
        var value_env = std.StringHashMap(u64).init(self.alloc);
        defer value_env.deinit();

        var args: GenericArgList = undefined;
        if (call.type_args.len > 0) {
            // RFC-0007 + RFC-0015: explicit generic arguments win; each argument
            // is matched against the declared parameter kind (type vs comptime).
            args = (try self.resolveGenericArgs(decl.name, decl.generics, call.type_args, call.span)) orelse return types.unknown_type;
            var ti: usize = 0;
            var vi: usize = 0;
            for (decl.generics) |g| {
                if (g.is_comptime) {
                    try value_env.put(g.name, args.values[vi]);
                    vi += 1;
                } else {
                    try type_subst.put(g.name, args.type_ids[ti]);
                    ti += 1;
                }
            }
        } else {
            // Inference cannot produce comptime values; require explicit args.
            for (decl.generics) |g| {
                if (g.is_comptime) {
                    try self.errf("E0500", call.span, "generic function '{s}' has comptime value parameter '{s}'; call it with explicit arguments, e.g. `{s}<T, {s}>`", .{ decl.name, g.name, decl.name, g.name });
                    return types.unknown_type;
                }
            }
            for (decl.generics) |g| {
                var found: ?TypeId = null;
                for (decl.params, 0..) |p, i| {
                    if (i >= arg_tys.items.len) break;
                    if (try self.inferSubst(p.ty, arg_tys.items[i], g.name, &type_subst)) |t| {
                        found = t;
                        break;
                    }
                }
                if (found == null) {
                    try self.errf("E0502", call.span, "cannot infer type parameter '{s}' of generic function '{s}' from the call arguments; add a concrete argument that mentions it or use explicit type arguments", .{ g.name, decl.name });
                    try type_subst.put(g.name, types.unknown_type);
                }
            }
            // Integer/float literals infer as concrete default types.
            for (decl.generics) |g| {
                if (type_subst.getPtr(g.name)) |tp| {
                    const tt = self.ctx.get(tp.*);
                    if (tagOf(tt) == .comptime_int) tp.* = self.t_i32;
                    if (tagOf(tt) == .comptime_float) tp.* = self.t_f64;
                }
            }
            var type_ids = try self.alloc.alloc(TypeId, decl.generics.len);
            for (decl.generics, 0..) |g, i| {
                type_ids[i] = type_subst.get(g.name) orelse types.unknown_type;
                if (type_ids[i] == types.unknown_type) return types.unknown_type;
                try type_subst.put(g.name, type_ids[i]);
            }
            args = try self.genericArgsFromTypeIds(decl.name, type_ids);
        }
        const ret = try self.instantiateGenericFn(decl, args, call.span);
        const mangled = args.mangled;
        // RFC-0004: codegen resolves the C symbol via Program.call_mangled.
        if (self.prog.fn_sigs.contains(mangled)) {
            try self.prog.call_mangled.put(call_expr, mangled);
        }
        // Coerce arguments against the substituted parameter types; `[N]T`
        // parameters resolve through the comptime value environment.
        const saved_ct = self.active_comptime;
        self.active_comptime = &value_env;
        defer self.active_comptime = saved_ct;
        for (decl.params, 0..) |p, i| {
            if (i >= call.args.len) break;
            const saved = self.active_subst;
            self.active_subst = &type_subst;
            const want = try self.resolveType(p.ty, p.span);
            self.active_subst = saved;
            if (want != types.unknown_type) {
                const at = arg_tys.items[i];
                _ = try self.expectValue(call.args[i], at, want, ast.exprSpan(call.args[i]));
                if (p.is_mut) try self.requireMutableArg(call.args[i], decl.name, i);
                try self.consumeValue(call.args[i], want, ast.exprSpan(call.args[i]));
            }
        }
        if (self.prog.fn_sigs.get(mangled)) |sig| {
            try self.setCalleeFuncType(call.callee, sig);
        }
        return ret;
    }

    fn findGenericMethodInstantiation(self: *Checker, base_name: []const u8, type_args: []const TypeId) ?*const types.Instantiation {
        if (self.prog.findInstantiation(base_name, type_args)) |inst| {
            if (inst.kind == .func) return inst;
        }
        for (self.prog.instantiations.items) |*inst| {
            if (inst.kind != .func) continue;
            if (!std.mem.eql(u8, inst.base_name, base_name)) continue;
            if (inst.type_args.len != type_args.len) continue;
            var same = true;
            for (inst.type_args, type_args) |x, y| {
                if (x != y) {
                    same = false;
                    break;
                }
            }
            if (same) return inst;
        }
        return null;
    }

    fn coerceArgsWithTypes(self: *Checker, call: anytype, sig: types.FnSig, arg_tys: []const TypeId, fn_name: []const u8, first: usize) !void {
        const want = sig.params.len - first;
        if (call.args.len != want) {
            try self.errf("E0202", call.span, "function '{s}' expects {d} argument(s), found {d}", .{ fn_name, want, call.args.len });
        }
        const n = @min(call.args.len, want);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const pi = sig.params[first + i];
            _ = try self.expectValue(call.args[i], arg_tys[i], pi.ty, ast.exprSpan(call.args[i]));
            if (pi.mutable) try self.requireMutableArg(call.args[i], fn_name, i);
            try self.consumeValue(call.args[i], pi.ty, ast.exprSpan(call.args[i]));
        }
    }

    /// RFC-0007: instantiate a method with its own type parameters for a known
    /// aggregate instance (combined env: aggregate generics ++ method generics).
    fn callGenericMethod(self: *Checker, call: anytype, fld: anytype, base_ty: TypeId, mdecl: *const ast.FnDecl, call_expr: *const ast.Expr) !TypeId {
        const agg_name = self.aggregateNameOf(base_ty) orelse {
            try self.errf("E0202", fld.span, "type '{s}' has no methods", .{self.describe(base_ty)});
            return types.unknown_type;
        };
        const ctx_key = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ agg_name, mdecl.name });
        const ctx = self.generic_methods.get(ctx_key) orelse {
            try self.errf("E0500", fld.span, "generic method '{s}' cannot be instantiated for '{s}' in M2-6 (unsupported shape)", .{ mdecl.name, self.describe(base_ty) });
            for (call.args) |a| _ = try self.checkExpr(a, null);
            return types.unknown_type;
        };
        // RFC-0015 minimal method form: comptime values come from the aggregate
        // parameter list; value params on the method itself are M3-ish.
        for (mdecl.generics) |g| {
            if (g.is_comptime) {
                try self.errf("E0500", fld.span, "comptime value parameters on methods themselves are not supported in M2-19 (minimal form); declare the value on the aggregate type instead", .{});
                for (call.args) |a| _ = try self.checkExpr(a, null);
                return types.unknown_type;
            }
        }
        var agg_value_env = try self.comptimeEnvFor(ctx.agg_generics, ctx.agg_values);
        defer agg_value_env.deinit();
        const saved_agg_ct = self.active_comptime;
        self.active_comptime = &agg_value_env;
        defer self.active_comptime = saved_agg_ct;
        const agg_ty = try self.ctx.add(.{ .named = agg_name });
        const first_param: usize = if (mdecl.params.len > 0 and mdecl.params[0].is_self) 1 else 0;
        // Receiver checks (mirror static method calls).
        if (first_param == 1) {
            if (typeRefPtrMutable(mdecl.params[0].ty)) |want_mut| {
                if (want_mut) {
                    const lv = try self.analyzeLValue(fld.obj);
                    if (!lv.valid or !lv.mutable) {
                        try self.errf("E0303", fld.span, "cannot call method '{s}' on an immutable value; the receiver is `&mut {s}`", .{ mdecl.name, self.describe(agg_ty) });
                    }
                }
                if (self.rootSymbolOf(fld.obj)) |root| try self.recordBorrow(root, want_mut, fld.span, false);
            } else if (!self.isCopyType(base_ty)) {
                try self.consumeValue(fld.obj, base_ty, fld.span);
            }
        }
        const want_args = mdecl.params.len - first_param;
        if (call.args.len != want_args) {
            try self.errf("E0202", call.span, "method '{s}' expects {d} argument(s), found {d}", .{ mdecl.name, want_args, call.args.len });
        }
        var arg_tys = std.ArrayList(TypeId).init(self.alloc);
        defer arg_tys.deinit();
        for (call.args) |a| try arg_tys.append(try self.checkExpr(a, null));

        var method_args = try self.alloc.alloc(TypeId, mdecl.generics.len);
        if (call.type_args.len > 0) {
            if (call.type_args.len != mdecl.generics.len) {
                try self.errf("E0500", call.span, "generic method '{s}' expects {d} explicit type argument(s), found {d} (M2-6 supports all-explicit or all-inferred, not partial)", .{ mdecl.name, mdecl.generics.len, call.type_args.len });
                return types.unknown_type;
            }
            for (mdecl.generics, call.type_args, 0..) |g, tref, i| {
                _ = g;
                const id = try self.resolveType(tref, call.span);
                if (id == types.unknown_type) return types.unknown_type;
                method_args[i] = id;
            }
        } else {
            // Infer the method's own type params from argument types, using an
            // aggregate-substituted clone of the declaration.
            var agg_names = std.ArrayList([]const u8).init(self.alloc);
            defer agg_names.deinit();
            for (ctx.agg_generics) |g| try agg_names.append(g.name);
            var agg_refs = std.ArrayList(*ast.TypeRef).init(self.alloc);
            defer agg_refs.deinit();
            for (ctx.agg_args) |t| {
                const r = (try types.typeToRef(self.ctx, self.alloc, t)) orelse {
                    try self.errf("E0500", fld.span, "cannot monomorphize generic method '{s}': aggregate type argument '{s}' has no source-level representation", .{ mdecl.name, self.describe(t) });
                    return types.unknown_type;
                };
                try agg_refs.append(r);
            }
            var env0 = instantiate.Env.init(self.alloc, agg_names.items, agg_refs.items);
            const subst_decl = try env0.fnDecl(ctx.decl, "infer$tmp");
            var subst = std.StringHashMap(TypeId).init(self.alloc);
            defer subst.deinit();
            for (mdecl.generics) |g| {
                var found: ?TypeId = null;
                for (subst_decl.params, 0..) |p, i| {
                    if (i < first_param) continue;
                    const ai = i - first_param;
                    if (ai >= arg_tys.items.len) break;
                    if (try self.inferSubst(p.ty, arg_tys.items[ai], g.name, &subst)) |t| {
                        found = t;
                        break;
                    }
                }
                if (found == null) {
                    try self.errf("E0502", call.span, "cannot infer type parameter '{s}' of generic method '{s}' from the call arguments; add an argument that mentions it or use explicit type arguments", .{ g.name, mdecl.name });
                    try subst.put(g.name, types.unknown_type);
                }
            }
            for (mdecl.generics) |g| {
                if (subst.getPtr(g.name)) |tp| {
                    const tt = self.ctx.get(tp.*);
                    if (tagOf(tt) == .comptime_int) tp.* = self.t_i32;
                    if (tagOf(tt) == .comptime_float) tp.* = self.t_f64;
                }
            }
            for (mdecl.generics, 0..) |g, i| {
                method_args[i] = subst.get(g.name) orelse types.unknown_type;
                if (method_args[i] == types.unknown_type) return types.unknown_type;
            }
        }
        try self.checkTypeParamConstraints(mdecl.generics, method_args, call.span, ctx_key);

        const base_name = try std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ agg_name, mdecl.name });
        const mangled = try self.mangleName(base_name, method_args);
        var combined = try self.alloc.alloc(TypeId, ctx.agg_args.len + method_args.len);
        for (ctx.agg_args, 0..) |t, i| combined[i] = t;
        for (method_args, 0..) |t, i| combined[ctx.agg_args.len + i] = t;

        if (self.findGenericMethodInstantiation(base_name, combined)) |inst| {
            if (self.prog.fn_sigs.get(inst.mangled)) |sig| {
                try self.prog.call_mangled.put(call_expr, inst.mangled);
                try self.coerceArgsWithTypes(call, sig, arg_tys.items, mdecl.name, first_param);
                try self.setCalleeFuncType(call.callee, sig);
                return sig.ret;
            }
        }
        if (self.generic_depth >= max_mono_depth) {
            try self.monoDepthExceeded(call.span, ctx_key, mangled);
            return types.unknown_type;
        }
        // Combined substitution environment for the clone.
        var param_names = std.ArrayList([]const u8).init(self.alloc);
        defer param_names.deinit();
        for (ctx.agg_generics) |g| try param_names.append(g.name);
        for (mdecl.generics) |g| try param_names.append(g.name);
        var arg_refs = std.ArrayList(*ast.TypeRef).init(self.alloc);
        defer arg_refs.deinit();
        var ati: usize = 0;
        var avi: usize = 0;
        for (ctx.agg_generics) |g| {
            if (g.is_comptime) {
                const r = try self.alloc.create(ast.TypeRef);
                r.* = .{ .int_lit = ctx.agg_values[avi] };
                avi += 1;
                try arg_refs.append(r);
            } else {
                const r = (try types.typeToRef(self.ctx, self.alloc, ctx.agg_args[ati])) orelse return types.unknown_type;
                ati += 1;
                try arg_refs.append(r);
            }
        }
        for (method_args) |t| {
            const r = (try types.typeToRef(self.ctx, self.alloc, t)) orelse return types.unknown_type;
            try arg_refs.append(r);
        }
        var env = instantiate.Env.init(self.alloc, param_names.items, arg_refs.items);
        const clone = try env.fnDecl(ctx.decl, mangled);
        const sig = try self.buildFnSigFor(clone, mangled, ctx.agg_ty, null, &.{});
        try self.prog.fn_sigs.put(mangled, sig);
        var combined_names = std.ArrayList([]const u8).init(self.alloc);
        defer combined_names.deinit();
        var nti: usize = 0;
        var nvi: usize = 0;
        for (ctx.agg_generics) |g| {
            if (g.is_comptime) {
                try combined_names.append(try std.fmt.allocPrint(self.alloc, "{d}", .{ctx.agg_values[nvi]}));
                nvi += 1;
            } else {
                try combined_names.append(self.describe(ctx.agg_args[nti]));
                nti += 1;
            }
        }
        for (method_args) |t| try combined_names.append(self.describe(t));
        try self.prog.instantiations.append(.{
            .base_name = base_name,
            .kind = .func,
            .type_args = try self.alloc.dupe(TypeId, combined),
            .type_names = try combined_names.toOwnedSlice(),
            .mangled = mangled,
            .fn_decl = clone,
        });
        try self.recordComptimeValues(mangled, ctx.agg_values);
        try self.prog.call_mangled.put(call_expr, mangled);
        try self.coerceArgsWithTypes(call, sig, arg_tys.items, mdecl.name, first_param);
        if (!self.in_progress.contains(mangled)) {
            try self.in_progress.put(mangled, {});
            self.generic_depth += 1;
            try self.inst_stack.append(mangled);
            defer {
                _ = self.inst_stack.pop();
                self.generic_depth -= 1;
            }
            try self.checkFnBody(clone, ctx.agg_ty, null);
            _ = self.in_progress.remove(mangled);
        }
        try self.setCalleeFuncType(call.callee, sig);
        return sig.ret;
    }

    fn inferSubst(self: *Checker, ref: *const ast.TypeRef, actual: TypeId, gname: []const u8, map: *std.StringHashMap(TypeId)) !?TypeId {
        switch (ref.*) {
            .named => |n| {
                if (n.args.len == 0) {
                    if (std.mem.eql(u8, n.name, gname)) {
                        try map.put(gname, actual);
                        return actual;
                    }
                    return null;
                }
                // Generic aggregate pattern `Channel<T>` against an instance
                // `Channel$i32`: recover arg types from Program.instantiations
                // and infer recursively (RFC-0007/0010: `&Channel<T>` args).
                const t = self.ctx.get(actual);
                if (tagOf(t) != .named) return null;
                const inst = self.findInstantiationByMangled(t.named) orelse return null;
                if (!std.mem.eql(u8, inst.base_name, n.name) or inst.type_args.len != n.args.len) return null;
                for (n.args, inst.type_args) |arg_ref, arg_ty| {
                    if (try self.inferSubst(arg_ref, arg_ty, gname, map)) |found| return found;
                }
                return null;
            },
            .int_lit, .array_param => return null,
            .slice => |child| {
                const t = self.ctx.get(actual);
                switch (t) {
                    .slice => |e| return self.inferSubst(child, e, gname, map),
                    .str => return self.inferSubst(child, self.t_u8, gname, map),
                    else => return null,
                }
            },
            .array => |a| {
                const t = self.ctx.get(actual);
                if (tagOf(t) == .array and t.array.len == a.len) return self.inferSubst(a.elem, t.array.elem, gname, map);
                return null;
            },
            .optional => |child| {
                const t = self.ctx.get(actual);
                if (tagOf(t) == .optional) return self.inferSubst(child, t.optional, gname, map);
                return null;
            },
            .error_union => |child| {
                const t = self.ctx.get(actual);
                if (tagOf(t) == .error_union) return self.inferSubst(child, t.error_union, gname, map);
                return null;
            },
            .ptr => |p| {
                const t = self.ctx.get(actual);
                if (tagOf(t) == .ptr) return self.inferSubst(p.child, t.ptr.child, gname, map);
                return null;
            },
            .raw_ptr => |p| {
                const t = self.ctx.get(actual);
                if (tagOf(t) == .raw_ptr) return self.inferSubst(p.child, t.raw_ptr.child, gname, map);
                return null;
            },
            .many_ptr => |child| {
                const t = self.ctx.get(actual);
                if (tagOf(t) == .many_ptr) return self.inferSubst(child, t.many_ptr, gname, map);
                return null;
            },
            else => return null,
        }
    }

    fn typeIdToRef(self: *Checker, id: TypeId) !?*ast.TypeRef {
        return types.typeToRef(self.ctx, self.alloc, id);
    }

    /// Convert type arguments back to source-level TypeRefs + display names.
    fn concreteTypeRefs(self: *Checker, type_args: []const TypeId, span: Span, decl: *const ast.FnDecl) ![]const *ast.TypeRef {
        const refs = try self.alloc.alloc(*ast.TypeRef, type_args.len);
        for (type_args, 0..) |t, i| {
            refs[i] = (try self.typeIdToRef(t)) orelse {
                try self.errf("E0500", span, "cannot monomorphize generic function '{s}': type argument '{s}' has no source-level representation", .{ decl.name, self.describe(t) });
                return error.ConcreteTypeRefUnavailable;
            };
        }
        return refs;
    }

    fn concreteTypeNames(self: *Checker, type_args: []const TypeId) ![]const []const u8 {
        const names = try self.alloc.alloc([]const u8, type_args.len);
        for (type_args, 0..) |t, i| names[i] = self.describe(t);
        return names;
    }

    fn instantiateGenericFn(self: *Checker, decl: *const ast.FnDecl, args: GenericArgList, span: Span) !TypeId {
        // E0502 was already reported for unknown inference results; do not
        // attempt to monomorphize with `<unknown>`.
        for (args.type_ids) |t| {
            if (t == types.unknown_type) return types.unknown_type;
        }
        const mangled = args.mangled;

        // §5.4.3 dedup: an equivalent instantiation is reused, never re-cloned.
        if (self.findFuncInstantiationByMangled(mangled)) |existing| {
            if (self.prog.fn_sigs.get(existing.mangled)) |sig| return sig.ret;
            return types.unknown_type;
        }

        // RFC-0004: bound monomorphization depth; report the instantiation chain.
        if (self.generic_depth >= max_mono_depth) {
            if (!self.depth_limit_reported) {
                self.depth_limit_reported = true;
                var chain = std.ArrayList(u8).init(self.alloc);
                defer chain.deinit();
                for (self.inst_stack.items, 0..) |m, i| {
                    if (i > 0) try chain.appendSlice(" -> ");
                    try chain.appendSlice(m);
                }
                if (chain.items.len > 0) try chain.appendSlice(" -> ");
                try chain.appendSlice(mangled);
                try self.errf("E0509", span, "monomorphization depth limit ({d}) exceeded while instantiating '{s}'; instantiation chain: {s}", .{ max_mono_depth, decl.name, chain.items });
            }
            return types.unknown_type;
        }

        try self.checkGenericArgConstraints(decl.generics, args, span, decl.name);

        // Deep-clone the declaration with all generic params substituted; value
        // parameters use synthetic `.int_lit` type refs for instantiate.Env.
        const arg_refs = self.genericArgRefs(args.order, span, decl.name) catch |e| {
            if (e == error.ConcreteTypeRefUnavailable) return types.unknown_type;
            return e;
        };
        var param_names = std.ArrayList([]const u8).init(self.alloc);
        defer param_names.deinit();
        for (decl.generics) |g| try param_names.append(g.name);
        var env = instantiate.Env.init(self.alloc, param_names.items, arg_refs);
        const clone = try env.fnDecl(decl, mangled);

        // Value environment for any `[N]T` still present during signature build.
        var value_env = try self.comptimeEnvFor(decl.generics, args.values);
        defer value_env.deinit();
        const saved_comptime = self.active_comptime;
        self.active_comptime = &value_env;
        defer self.active_comptime = saved_comptime;

        // Register the instantiated signature (decl = clone, concrete names).
        const sig = try self.buildFnSigFor(clone, mangled, null, null, args.names);
        try self.prog.fn_sigs.put(mangled, sig);
        try self.prog.instantiations.append(.{
            .base_name = decl.name,
            .kind = .func,
            .type_args = try self.alloc.dupe(TypeId, args.type_ids),
            .type_names = args.names,
            .mangled = mangled,
            .fn_decl = clone,
        });
        try self.recordComptimeValues(mangled, args.values);

        // Check the clone as an ordinary concrete function.
        if (!self.in_progress.contains(mangled)) {
            try self.in_progress.put(mangled, {});
            self.generic_depth += 1;
            try self.inst_stack.append(mangled);
            defer {
                _ = self.inst_stack.pop();
                self.generic_depth -= 1;
            }
            try self.checkFnBody(clone, null, null);
            _ = self.in_progress.remove(mangled);
        }
        return sig.ret;
    }

    fn checkGenericConstraints(self: *Checker, decl: *const ast.FnDecl, type_args: []const TypeId, span: Span) !void {
        for (decl.generics, type_args) |g, t| {
            for (g.constraints) |c| {
                const cr = try self.checkConstraintDetailed(t, c);
                if (!cr.ok) try self.reportConstraintFailure(t, c, g.name, decl.name, span, cr.detail);
            }
        }
    }

    const ConstraintResult = struct {
        ok: bool,
        /// Empty for builtin constraints (generic message is used); detailed
        /// explanation for interface constraints (missing methods/signatures).
        detail: []const u8 = "",
    };

    fn isInterfaceConstraint(self: *Checker, constraint: []const u8) bool {
        // Builtin constraints keep their existing behavior; a declared concrete
        // (non-generic) interface name is enforced structurally.
        if (std.mem.eql(u8, constraint, "Copy") or std.mem.eql(u8, constraint, "Numeric") or
            std.mem.eql(u8, constraint, "Ordered") or std.mem.eql(u8, constraint, "Equatable") or
            std.mem.eql(u8, constraint, "Send") or std.mem.eql(u8, constraint, "Sync") or
            std.mem.eql(u8, constraint, "Hash")) return false;
        return self.prog.interfaces.contains(constraint) or
            (self.iface_decls.get(constraint) != null and self.iface_decls.get(constraint).?.generics.len == 0);
    }

    fn sigsCompatible(self: *Checker, a: types.FnSig, b: types.FnSig) bool {
        _ = self;
        if (a.params.len != b.params.len or a.ret != b.ret) return false;
        for (a.params, b.params) |pa, pb| {
            if (pa.ty != pb.ty or pa.mutable != pb.mutable) return false;
        }
        return true;
    }

    fn sigSummary(self: *Checker, sig: types.FnSig) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        defer out.deinit();
        try out.appendSlice("fn (");
        for (sig.params, 0..) |p, i| {
            if (i > 0) try out.appendSlice(", ");
            if (p.mutable) try out.appendSlice("mut ");
            try out.appendSlice(self.describe(p.ty));
        }
        try out.appendSlice(") -> ");
        try out.appendSlice(self.describe(sig.ret));
        return try out.toOwnedSlice();
    }

    fn checkInterfaceConstraint(self: *Checker, t: TypeId, iface_name: []const u8) !ConstraintResult {
        const iface_decl = self.iface_decls.get(iface_name) orelse
            return .{ .ok = false, .detail = try std.fmt.allocPrint(self.alloc, "unknown interface '{s}'", .{iface_name}) };
        const ty = self.ctx.get(t);
        if (tagOf(ty) != .named) {
            return .{ .ok = false, .detail = try std.fmt.allocPrint(self.alloc, "type '{s}' is not an aggregate; interfaces can only be implemented for struct/class types", .{self.describe(t)}) };
        }
        const tname = ty.named;
        if (std.mem.startsWith(u8, tname, "dyn ")) {
            return .{ .ok = false, .detail = try std.fmt.allocPrint(self.alloc, "type '{s}' is a `dyn` value; constraints require a concrete implementing type", .{tname}) };
        }
        // Locate the impl declaration for (interface, target instance). Matching
        // works before fillTypes registers Program.impls.
        var impl_decl: ?*const ast.ImplDecl = null;
        for (self.impl_decls.items) |d| {
            if (!std.mem.eql(u8, d.interface, iface_name)) continue;
            var matches = false;
            if (d.target_args.len == 0) {
                matches = std.mem.eql(u8, d.target, tname);
            } else {
                var ids = try self.alloc.alloc(TypeId, d.target_args.len);
                var ok = true;
                for (d.target_args, 0..) |a, i| {
                    const id = try self.resolveType(a, d.span);
                    if (id == types.unknown_type) {
                        ok = false;
                        break;
                    }
                    ids[i] = id;
                }
                if (ok) {
                    const mangled = try self.mangleName(d.target, ids);
                    matches = std.mem.eql(u8, mangled, tname);
                }
            }
            if (matches) {
                impl_decl = d;
                break;
            }
        }
        var missing = std.ArrayList([]const u8).init(self.alloc);
        defer missing.deinit();
        var mismatches = std.ArrayList([]const u8).init(self.alloc);
        defer mismatches.deinit();
        if (impl_decl == null) {
            for (iface_decl.methods) |m| {
                if (m.generics.len == 0) try missing.append(m.name);
            }
        } else {
            const id = impl_decl.?;
            for (iface_decl.methods) |im| {
                if (im.generics.len > 0) continue; // reported as E0500 at declaration
                var impl_m: ?*const ast.FnDecl = null;
                for (id.methods) |mm| {
                    if (std.mem.eql(u8, mm.name, im.name)) {
                        impl_m = mm;
                        break;
                    }
                }
                const mm = impl_m orelse {
                    try missing.append(im.name);
                    continue;
                };
                const key = try std.fmt.allocPrint(self.alloc, "constraint {s}.{s}", .{ tname, im.name });
                const iface_sig = try self.buildFnSigFor(im, key, t, null, &.{});
                const impl_sig = try self.buildFnSigFor(mm, key, t, null, &.{});
                if (!self.sigsCompatible(iface_sig, impl_sig)) {
                    try mismatches.append(try std.fmt.allocPrint(self.alloc, "'{s}' (expected {s}, found {s})", .{ im.name, try self.sigSummary(iface_sig), try self.sigSummary(impl_sig) }));
                }
            }
        }
        if (missing.items.len == 0 and mismatches.items.len == 0) return .{ .ok = true };
        var detail = std.ArrayList(u8).init(self.alloc);
        defer detail.deinit();
        try detail.writer().print("type '{s}' does not satisfy interface '{s}'", .{ tname, iface_name });
        if (impl_decl == null) {
            try detail.writer().print("; no `impl {s} for {s}` was found", .{ iface_name, tname });
        }
        if (missing.items.len > 0) {
            try detail.appendSlice("; missing method(s): ");
            for (missing.items, 0..) |m, i| {
                if (i > 0) try detail.appendSlice(", ");
                try detail.appendSlice(m);
            }
        }
        if (mismatches.items.len > 0) {
            try detail.appendSlice("; signature mismatch: ");
            for (mismatches.items, 0..) |m, i| {
                if (i > 0) try detail.appendSlice("; ");
                try detail.appendSlice(m);
            }
        }
        return .{ .ok = false, .detail = try detail.toOwnedSlice() };
    }

    fn checkConstraintDetailed(self: *Checker, t: TypeId, constraint: []const u8) !ConstraintResult {
        if (self.isInterfaceConstraint(constraint)) return self.checkInterfaceConstraint(t, constraint);
        if (self.satisfiesConstraint(t, constraint)) return .{ .ok = true };
        return .{ .ok = false };
    }

    fn reportConstraintFailure(self: *Checker, t: TypeId, constraint: []const u8, param_name: []const u8, owner: []const u8, span: Span, detail: []const u8) !void {
        if (detail.len > 0) {
            try self.errf("E0501", span, "type '{s}' does not satisfy constraint '{s}' on type parameter '{s}' of '{s}': {s}", .{ self.describe(t), constraint, param_name, owner, detail });
        } else {
            try self.errf("E0501", span, "type '{s}' does not satisfy constraint '{s}' on type parameter '{s}' of '{s}'", .{ self.describe(t), constraint, param_name, owner });
        }
    }

    fn satisfiesConstraint(self: *Checker, t: TypeId, constraint: []const u8) bool {
        const ty = self.ctx.get(t);
        const tag = tagOf(ty);
        if (std.mem.eql(u8, constraint, "Copy")) return self.isCopyType(t);
        if (std.mem.eql(u8, constraint, "Numeric")) return self.isNumericType(t);
        if (std.mem.eql(u8, constraint, "Ordered")) {
            return self.isNumericType(t) or tag == .char_ or tag == .bool_ or tag == .str;
        }
        if (std.mem.eql(u8, constraint, "Equatable")) {
            return self.isCopyType(t) or tag == .str or self.isPointerLike(t);
        }
        // M1: unknown constraints (Send/Sync/user interfaces) are accepted.
        return true;
    }

    fn isPointerLike(self: *Checker, t: TypeId) bool {
        const ty = self.ctx.get(t);
        return switch (ty) {
            .ptr, .raw_ptr, .many_ptr, .slice, .str => true,
            else => false,
        };
    }

    // -- operators ----------------------------------------------------------

    fn exprUnary(self: *Checker, x: anytype) !TypeId {
        switch (x.op) {
            .addr_of => {
                const ty = try self.checkExpr(x.operand, null);
                if (self.rootSymbolOf(x.operand)) |root| {
                    try self.recordBorrow(root, false, x.span, self.borrow_escape);
                }
                return self.ctx.add(.{ .ptr = .{ .child = ty, .mutable = false } });
            },
            .addr_of_mut => {
                const lv = try self.analyzeLValue(x.operand);
                if (!lv.valid) return types.unknown_type;
                if (!lv.mutable) {
                    const root_name = if (lv.root) |r| r.name else "value";
                    const kind = if (lv.root) |r| r.kind else .local;
                    switch (kind) {
                        .param => try self.errf("E0303", x.span, "cannot take `&mut` of immutable parameter '{s}'; declare it as `mut {s}`", .{ root_name, root_name }),
                        .self_ => try self.errf("E0303", x.span, "cannot take `&mut` through a shared reference `self`; the receiver must be `&mut`", .{}),
                        else => try self.errf("E0303", x.span, "cannot take `&mut` of immutable binding '{s}'; declare it with `var`", .{root_name}),
                    }
                } else if (lv.root) |root| {
                    try self.recordBorrow(root, true, x.span, self.borrow_escape);
                }
                return self.ctx.add(.{ .ptr = .{ .child = lv.ty, .mutable = true } });
            },
            .deref => {
                var ty = try self.checkExpr(x.operand, null);
                if (try self.autoPropagated(x.operand, ty)) |inner| ty = inner;
                const tv = self.ctx.get(ty);
                const tag = tagOf(tv);
                if (tag == .raw_ptr or tag == .many_ptr) {
                    _ = try self.requireUnsafe(x.span, "dereferencing a raw pointer");
                }
                return switch (tv) {
                    .ptr => |p| p.child,
                    .raw_ptr => |p| p.child,
                    .many_ptr => |c| c,
                    else => blk: {
                        try self.errf("E0202", x.span, "cannot dereference a value of type '{s}'", .{self.describe(ty)});
                        break :blk types.unknown_type;
                    },
                };
            },
            .neg => {
                var ty = try self.checkExpr(x.operand, null);
                if (try self.autoPropagated(x.operand, ty)) |inner| ty = inner;
                if (!self.isNumericType(ty)) {
                    try self.errf("E0202", x.span, "unary `-` requires a numeric operand, found '{s}'", .{self.describe(ty)});
                }
                return ty;
            },
            .not => {
                var ty = try self.checkExpr(x.operand, null);
                if (try self.autoPropagated(x.operand, ty)) |inner| ty = inner;
                _ = try self.expectValue(x.operand, ty, self.t_bool, x.span);
                return self.t_bool;
            },
            .bit_not => {
                var ty = try self.checkExpr(x.operand, null);
                if (try self.autoPropagated(x.operand, ty)) |inner| ty = inner;
                if (!self.isIntegerType(ty)) {
                    try self.errf("E0202", x.span, "`~` requires an integer operand, found '{s}'", .{self.describe(ty)});
                }
                return ty;
            },
        }
    }

    fn exprBinary(self: *Checker, x: anytype) !TypeId {
        var lt = try self.checkExpr(x.lhs, null);
        var rt = try self.checkExpr(x.rhs, null);
        if (try self.autoPropagated(x.lhs, lt)) |inner| lt = inner;
        if (try self.autoPropagated(x.rhs, rt)) |inner| rt = inner;
        const ltag = tagOf(self.ctx.get(lt));
        const rtag = tagOf(self.ctx.get(rt));
        // Consume nullable/fallible mismatches with actionable diagnostics first.
        if (ltag == .error_union) {
            try self.errf("E0601", ast.exprSpan(x.lhs), "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(lt)});
            return self.t_bool;
        }
        if (rtag == .error_union) {
            try self.errf("E0601", ast.exprSpan(x.rhs), "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(rt)});
            return self.t_bool;
        }
        if (ltag == .optional) {
            try self.errf("E0401", ast.exprSpan(x.lhs), "expected a value, found optional '{s}'; handle it with `if (x) |v|`, `orelse`, or `.?`", .{self.describe(lt)});
            return self.t_bool;
        }
        if (rtag == .optional) {
            try self.errf("E0401", ast.exprSpan(x.rhs), "expected a value, found optional '{s}'; handle it with `if (x) |v|`, `orelse`, or `.?`", .{self.describe(rt)});
            return self.t_bool;
        }
        switch (x.op) {
            .and_, .or_ => {
                try self.errfOrExpectBool(x.lhs, lt);
                try self.errfOrExpectBool(x.rhs, rt);
                return self.t_bool;
            },
            .eq, .ne => {
                if (ltag == .null_type or rtag == .null_type) {
                    if (ltag == .null_type and rtag == .null_type) {
                        try self.errf("E0202", x.span, "cannot compare `null` with `null`", .{});
                    }
                    return self.t_bool;
                }
                if (self.isNumericType(lt) and self.isNumericType(rt)) {
                    _ = try self.unifyBinaryOperands(x.lhs, lt, x.rhs, rt, x.span);
                    return self.t_bool;
                }
                if (ltag == .str and rtag == .str) return self.t_bool;
                if (ltag == .bool_ and rtag == .bool_) return self.t_bool;
                if (ltag == .char_ and rtag == .char_) return self.t_bool;
                if (ltag == .named and rtag == .named and std.mem.eql(u8, self.ctx.get(lt).named, self.ctx.get(rt).named)) return self.t_bool;
                if (self.isPointerLike(lt) and self.isPointerLike(rt)) return self.t_bool;
                if (lt == rt) return self.t_bool;
                try self.errf("E0202", x.span, "cannot compare '{s}' with '{s}'", .{ self.describe(lt), self.describe(rt) });
                return self.t_bool;
            },
            .lt, .le, .gt, .ge => {
                if (ltag == .str and rtag == .str) return self.t_bool;
                if (!self.isNumericType(lt) or !self.isNumericType(rt)) {
                    try self.errf("E0202", x.span, "comparison requires numeric operands, found '{s}' and '{s}'", .{ self.describe(lt), self.describe(rt) });
                    return self.t_bool;
                }
                _ = try self.unifyBinaryOperands(x.lhs, lt, x.rhs, rt, x.span);
                return self.t_bool;
            },
            .add, .sub => {
                if (self.isRawPointerType(lt) or self.isRawPointerType(rt)) {
                    _ = try self.requireUnsafe(x.span, "raw pointer arithmetic");
                    return lt;
                }
                if (!self.isNumericType(lt) or !self.isNumericType(rt)) {
                    try self.errf("E0202", x.span, "arithmetic requires numeric operands, found '{s}' and '{s}'", .{ self.describe(lt), self.describe(rt) });
                    return types.unknown_type;
                }
                return self.unifyBinaryOperands(x.lhs, lt, x.rhs, rt, x.span);
            },
            .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                if (!self.isNumericType(lt) or !self.isNumericType(rt)) {
                    try self.errf("E0202", x.span, "operator requires numeric operands, found '{s}' and '{s}'", .{ self.describe(lt), self.describe(rt) });
                    return types.unknown_type;
                }
                if (x.op == .bit_and or x.op == .bit_or or x.op == .bit_xor or x.op == .shl or x.op == .shr) {
                    if (!self.isIntegerType(lt) or !self.isIntegerType(rt)) {
                        try self.errf("E0202", x.span, "bitwise/shift operators require integer operands, found '{s}' and '{s}'", .{ self.describe(lt), self.describe(rt) });
                        return types.unknown_type;
                    }
                }
                if (x.op == .shl or x.op == .shr) {
                    if (tagOf(self.ctx.get(lt)) == .comptime_int) {
                        // literal shiftee defaults to i32
                        return self.t_i32;
                    }
                    return lt;
                }
                return self.unifyBinaryOperands(x.lhs, lt, x.rhs, rt, x.span);
            },
        }
    }

    fn isRawPointerType(self: *Checker, t: TypeId) bool {
        const tag = tagOf(self.ctx.get(t));
        return tag == .raw_ptr or tag == .many_ptr;
    }

    fn errfOrExpectBool(self: *Checker, e: *ast.Expr, ty: TypeId) !void {
        _ = try self.expectValue(e, ty, self.t_bool, ast.exprSpan(e));
    }

    fn unifyBinaryOperands(self: *Checker, lhs: *ast.Expr, lt: TypeId, rhs: *ast.Expr, rt: TypeId, span: Span) !TypeId {
        _ = lhs;
        _ = rhs;
        if (lt == rt) return lt;
        if (tagOf(self.ctx.get(lt)) == .comptime_int) {
            if (tagOf(self.ctx.get(rt)) == .int) return rt;
        }
        if (tagOf(self.ctx.get(rt)) == .comptime_int) {
            if (tagOf(self.ctx.get(lt)) == .int) return lt;
        }
        if (tagOf(self.ctx.get(lt)) == .comptime_float) {
            if (tagOf(self.ctx.get(rt)) == .float) return rt;
        }
        if (tagOf(self.ctx.get(rt)) == .comptime_float) {
            if (tagOf(self.ctx.get(lt)) == .float) return lt;
        }
        if (tagOf(self.ctx.get(lt)) == .comptime_int and tagOf(self.ctx.get(rt)) == .comptime_int) return self.t_comptime_int;
        try self.errf("E0202", span, "operands have different types '{s}' and '{s}'; use an explicit `as` cast", .{ self.describe(lt), self.describe(rt) });
        return lt;
    }

    // -- aggregates ---------------------------------------------------------

    fn exprStructInit(self: *Checker, x: anytype, expected: ?TypeId) !TypeId {
        var ty: TypeId = types.unknown_type;
        // When explicit args conflict with the context type we report one E0202
        // here and return the context type so the parent coercion doesn't repeat
        // the same mismatch diagnostic (the program is erroneous either way).
        var coerced_to: ?TypeId = null;
        if (x.type_args.len > 0) {
            // RFC-0007: `Box<i32> { ... }` — explicit type arguments win; when a
            // context type is also present it must match.
            // `alias.Box<i32> { ... }` names a type from another module: the
            // qualified resolver performs the same instantiation (+ visibility).
            ty = if (std.mem.indexOfScalar(u8, x.type_name, '.')) |dot|
                try self.resolveQualifiedType(x.type_name[0 .. dot], x.type_name[dot + 1 ..], x.type_args, x.span)
            else
                try self.instantiateGenericAggregate(x.type_name, x.type_args, x.span);
            if (ty == types.unknown_type) return types.unknown_type;
            if (expected) |exp| {
                if (valueExpectedId(self, exp)) |ve| {
                    if (ve != types.unknown_type and ve != ty) {
                        try self.errf("E0202", x.span, "explicit type arguments produce '{s}' but the context expects '{s}'", .{ self.describe(ty), self.describe(ve) });
                        coerced_to = ve;
                    }
                }
            }
        } else {
            ty = self.resolveStructInitType(x.type_name, expected, x.span) orelse return types.unknown_type;
        }
        const agg_name = self.aggregateNameOf(ty) orelse {
            try self.errf("E0202", x.span, "type '{s}' is not a struct or class", .{self.describe(ty)});
            return types.unknown_type;
        };
        const agg = self.prog.aggregates.get(agg_name) orelse return types.unknown_type;
        var seen = std.ArrayList([]const u8).init(self.alloc);
        defer seen.deinit();
        for (x.fields) |fi| {
            for (seen.items) |s| {
                if (std.mem.eql(u8, s, fi.name)) {
                    try self.errf("E0203", fi.span, "duplicate field '{s}' in '{s}' initializer", .{ fi.name, agg_name });
                }
            }
            try seen.append(fi.name);
            const idx = agg.fieldIndex(fi.name) orelse {
                try self.errf("E0203", fi.span, "struct '{s}' has no field '{s}'", .{ agg_name, fi.name });
                _ = try self.checkExpr(fi.value, null);
                continue;
            };
            const ft = agg.fields[idx].ty;
            const vt = try self.checkExpr(fi.value, ft);
            _ = try self.expectValue(fi.value, vt, ft, fi.span);
            try self.consumeValue(fi.value, ft, fi.span);
        }
        for (agg.fields) |fi| {
            var present = false;
            for (seen.items) |s| {
                if (std.mem.eql(u8, s, fi.name)) {
                    present = true;
                    break;
                }
            }
            if (!present) {
                try self.errf("E0203", x.span, "missing field '{s}' in '{s}' initializer", .{ fi.name, agg_name });
            }
        }
        return coerced_to orelse ty;
    }

    /// `let b: Box<i32> = Box { ... }` — the expected type resolves the
    /// instantiation (RFC-0005 §"struct init"); explicit type args in the
    /// initializer are turbofish (M2-4). `bare` is the declared type name (never
    /// module-qualified), because aggregate names carry no `.`.
    fn structInitExpectedMatch(self: *Checker, expected: ?TypeId, bare: []const u8) ?TypeId {
        const exp = expected orelse return null;
        const ve = valueExpectedId(self, exp) orelse return null;
        const t = self.ctx.get(ve);
        if (tagOf(t) != .named) return null;
        const nm = t.named;
        if (std.mem.eql(u8, nm, bare)) return ve; // ordinary aggregate
        if (nm.len > bare.len and std.mem.startsWith(u8, nm, bare) and nm[bare.len] == '$') {
            return ve; // instantiated generic aggregate (mangled)
        }
        return null;
    }

    fn resolveStructInitType(self: *Checker, type_name: []const u8, expected: ?TypeId, span: Span) ?TypeId {
        // `alias.Type { ... }` — a struct literal naming a type imported from
        // another module (RFC-0008). The parser keeps the dotted spelling; the
        // module alias is resolved exactly like a dotted type annotation.
        if (std.mem.indexOfScalar(u8, type_name, '.')) |dot| {
            const alias = type_name[0..dot];
            const member = type_name[dot + 1 ..];
            if (self.structInitExpectedMatch(expected, member)) |ve| return ve;
            if (self.prog.aggregates.contains(member)) {
                if (self.isGenericTypeName(member)) {
                    self.errf("E0502", span, "cannot infer the type arguments of generic aggregate '{s}'; add a type annotation like `let x: {s}<T> = {s} {{ ... }}`", .{ type_name, type_name, type_name }) catch {};
                    return null;
                }
                const id = self.resolveQualifiedType(alias, member, &.{}, span) catch return null;
                if (id == types.unknown_type) return null;
                return id;
            }
            // Unknown member: let the qualified resolver report unknown module
            // alias / unknown type / private type (E0201/E0205).
            _ = self.resolveQualifiedType(alias, member, &.{}, span) catch {};
            return null;
        }
        if (self.structInitExpectedMatch(expected, type_name)) |ve| return ve;
        if (self.prog.aggregates.contains(type_name)) {
            const agg = self.prog.aggregates.get(type_name).?;
            if (self.isGenericTypeName(type_name)) {
                self.errf("E0502", span, "cannot infer the type arguments of generic aggregate '{s}'; add a type annotation like `let x: {s}<T> = {s} {{ ... }}`", .{ type_name, type_name, type_name }) catch {};
                return null;
            }
            _ = agg;
            return self.ctx.add(.{ .named = type_name }) catch null;
        }
        self.errf("E0201", span, "unknown type '{s}'", .{type_name}) catch {};
        return null;
    }

    fn exprArrayLit(self: *Checker, x: anytype) !TypeId {
        const ty_ref = x.ty orelse {
            try self.errf("E0202", x.span, "array literal requires an explicit type, e.g. `[3]i32{{ ... }}`", .{});
            for (x.elems) |el| _ = try self.checkExpr(el, null);
            return types.unknown_type;
        };
        switch (ty_ref.*) {
            .array => |a| {
                const elem = try self.resolveType(a.elem, x.span);
                if (x.elems.len != a.len) {
                    try self.errf("E0202", x.span, "array literal has {d} element(s) but type '[{d}]{s}' expects {d}", .{ x.elems.len, a.len, self.describe(elem), a.len });
                }
                for (x.elems) |el| {
                    const vt = try self.checkExpr(el, elem);
                    _ = try self.expectValue(el, vt, elem, ast.exprSpan(el));
                    try self.consumeValue(el, elem, ast.exprSpan(el));
                }
                return self.ctx.add(.{ .array = .{ .len = a.len, .elem = elem } });
            },
            .inferred_array => |elem_ref| {
                const elem = try self.resolveType(elem_ref, x.span);
                for (x.elems) |el| {
                    const vt = try self.checkExpr(el, elem);
                    _ = try self.expectValue(el, vt, elem, ast.exprSpan(el));
                    try self.consumeValue(el, elem, ast.exprSpan(el));
                }
                return self.ctx.add(.{ .array = .{ .len = @intCast(x.elems.len), .elem = elem } });
            },
            else => {
                try self.errf("E0202", x.span, "array literal type must be `[N]T` or `[_]T`", .{});
                for (x.elems) |el| _ = try self.checkExpr(el, null);
                return types.unknown_type;
            },
        }
    }

    // -- enums --------------------------------------------------------------

    fn exprEnumLit(self: *Checker, x: anytype, expected: ?TypeId) !TypeId {
        const full_expected = expected;
        const exp = self.valueExpected(expected);
        if (exp) |e| {
            const t = self.ctx.get(e);
            if (tagOf(t) == .named) {
                if (self.prog.enums.get(t.named)) |en| {
                    return self.buildEnumLit(x, en, t.named);
                }
                if (tagOf(t) != .unknown) {
                    if (full_expected) |fe| {
                        if (tagOf(self.ctx.get(fe)) == .error_union) {
                            _ = try self.registerError(x.name);
                            return fe;
                        }
                    }
                    try self.errf("E0202", x.span, "type '{s}' is not an enum; cannot use '.{s}'", .{ self.describe(e), x.name });
                    return types.unknown_type;
                }
            }
        }
        // No usable expected type: look for a unique enum declaring this variant.
        var match_name: ?[]const u8 = null;
        var matches: usize = 0;
        var it = self.prog.enums.iterator();
        while (it.next()) |entry| {
            const en = entry.value_ptr.*;
            for (en.variants) |v| {
                if (std.mem.eql(u8, v.name, x.name)) {
                    matches += 1;
                    match_name = en.name;
                    break;
                }
            }
        }
        if (matches == 1) {
            const en = self.prog.enums.get(match_name.?).?;
            return self.buildEnumLit(x, en, match_name.?);
        }
        if (matches > 1) {
            try self.errf("E0202", x.span, "ambiguous enum variant '.{s}'; add an explicit type annotation", .{x.name});
            return types.unknown_type;
        }
        if (full_expected) |fe| {
            if (tagOf(self.ctx.get(fe)) == .error_union) {
                _ = try self.registerError(x.name);
                return fe;
            }
        }
        try self.errf("E0202", x.span, "cannot infer the enum type of '.{s}'; add a type annotation", .{x.name});
        return types.unknown_type;
    }

    fn buildEnumLit(self: *Checker, x: anytype, en: *types.EnumInfo, enum_name: []const u8) !TypeId {
        for (en.variants) |v| {
            if (!std.mem.eql(u8, v.name, x.name)) continue;
            if (v.payload) |pt| {
                if (x.payload) |p| {
                    const vt = try self.checkExpr(p, pt);
                    _ = try self.expectValue(p, vt, pt, ast.exprSpan(p));
                    try self.consumeValue(p, pt, ast.exprSpan(p));
                } else {
                    try self.errf("E0202", x.span, "enum variant '.{s}' has a payload but none was provided; use '.{s}(value)'", .{ x.name, x.name });
                }
            } else if (x.payload) |p| {
                try self.errf("E0202", x.span, "enum variant '.{s}' has no payload", .{x.name});
                _ = try self.checkExpr(p, null);
            }
            return self.ctx.add(.{ .named = enum_name });
        }
        try self.errf("E0202", x.span, "enum '{s}' has no variant '.{s}'", .{ enum_name, x.name });
        return types.unknown_type;
    }

    // -- casts / try / catch / optional ------------------------------------

    fn exprCast(self: *Checker, x: anytype) !TypeId {
        const target = try self.resolveType(x.ty, x.span);
        var from = try self.checkExpr(x.operand, null);
        if (try self.autoPropagated(x.operand, from)) |inner| from = inner;
        if (try self.castAllowed(from, target, x.span)) return target;
        try self.errf("E0202", x.span, "cannot cast '{s}' to '{s}'", .{ self.describe(from), self.describe(target) });
        return target;
    }

    fn castAllowed(self: *Checker, from: TypeId, to: TypeId, span: Span) !bool {
        if (from == to or from == types.unknown_type or to == types.unknown_type) return true;
        const ft = self.ctx.get(from);
        const tt = self.ctx.get(to);
        const ftag = tagOf(ft);
        const ttag = tagOf(tt);
        if (self.isNumericType(from) and self.isNumericType(to)) return true;
        if (ftag == .str and ttag == .slice) return true;
        if (ftag == .slice and ttag == .str) return true;
        // RFC-0011 (M2-10 HTTP callbacks): `fn(...)` values can be smuggled
        // through `*mut u8` (C `user` pointer) inside an unsafe context.
        // func->func is only an identity cast (same signature).
        if (ftag == .func or ttag == .func) {
            if (ftag == .func and ttag == .func) return from == to;
            if ((ftag == .func and ttag == .raw_ptr) or (ftag == .raw_ptr and ttag == .func)) {
                _ = try self.requireUnsafe(span, "function-pointer/number-pointer casts");
                return true;
            }
            return false;
        }
        if (self.isPointerLike(from) and self.isPointerLike(to)) {
            // Creating a raw pointer (`&x as *mut T`, `[*]u8 as *mut T`,
            // `*mut u8 as *mut T`) is an unsafe operation; the cast itself is
            // otherwise allowed for any pointer-like pair.
            if (ttag == .raw_ptr) {
                _ = try self.requireUnsafe(span, "pointer-to-raw-pointer casts");
            }
            return true;
        }
        if ((self.isPointerLike(from) and ttag == .int) or (ftag == .int and self.isPointerLike(to))) {
            // enum/int → pointer or pointer → int is only legal in unsafe code.
            _ = self.requireUnsafe(span, "pointer/integer casts") catch {};
            return true;
        }
        return false;
    }

    fn exprTry(self: *Checker, x: anytype) !TypeId {
        const op_ty = try self.checkExpr(x.operand, null);
        const inner = self.errorInner(op_ty) orelse {
            try self.errf("E0601", x.span, "`try` requires a fallible expression, found '{s}'", .{self.describe(op_ty)});
            return types.unknown_type;
        };
        const fn_ctx = self.currentFn() orelse return inner;
        if (!fn_ctx.is_fallible) {
            try self.errf("E0601", x.span, "cannot use `try` in function '{s}' returning '{s}'; handle the error with `catch` or change the return type to a `!T`", .{ fn_ctx.name, self.describe(fn_ctx.ret) });
        }
        try self.checkErrorPropagation(x.operand, x.span, "`try`");
        return inner;
    }

    fn exprTryBlock(self: *Checker, x: anytype, expected: ?TypeId) !TypeId {
        if (x.error_set != null) {
            try self.errf("E0605", x.span, "explicit error-set narrowing in block-level `try` is not supported in M2-1; use `try` on individual calls", .{});
        }
        const fn_ctx = self.currentFn() orelse {
            try self.errf("E0601", x.span, "block-level `try` requires a function context", .{});
            return types.unknown_type;
        };
        if (!fn_ctx.is_fallible) {
            try self.errf("E0601", x.span, "block-level `try` propagates errors, but function '{s}' returns '{s}'; change the return type to a `!T`", .{ fn_ctx.name, self.describe(fn_ctx.ret) });
        }
        self.in_try_block += 1;
        const res = try self.checkBlock(x.block, expected);
        self.in_try_block -= 1;
        return res.ty;
    }

    fn exprCatch(self: *Checker, x: anytype, expected: ?TypeId) !TypeId {
        const op_ty = try self.checkExpr(x.operand, null);
        const inner = self.errorInner(op_ty) orelse {
            try self.errf("E0601", x.span, "`catch` requires a fallible expression, found '{s}'", .{self.describe(op_ty)});
            const hty = try self.checkExpr(x.handler, expected);
            _ = hty;
            return types.unknown_type;
        };
        if (self.in_try_block > 0) {
            try self.errf("E0602", x.span, "a local `catch` inside a block-level `try` block is not allowed; the error is propagated automatically (remove the `catch` or use line-level `try`)", .{});
        }
        // Empty handler swallows the error (docs/m1-language.md §8.3).
        var empty_handler = false;
        switch (x.handler.*) {
            .block => |b| {
                if (b.stmts.len == 0 and b.tail == null) {
                    empty_handler = true;
                    try self.errf("E0603", x.span, "`catch` handler is empty and silently swallows the error; log it, convert it, or rethrow with `return err`", .{});
                }
            },
            else => {},
        }
        const handler_is_error = self.errorLitOf(x.handler) != null;
        const operand_ref = self.errRefOfExpr(x.operand);
        self.pushScope();
        defer self.popScope();
        if (x.binding) |b| {
            const bind_sym = try self.declareSymbol(b, self.t_error, false, .local, x.span);
            switch (operand_ref) {
                .set => |s| bind_sym.err_set = s,
                .variant => |v| bind_sym.err_set = v.set,
                else => bind_sym.err_set = null,
            }
        }
        const hty = if (handler_is_error) try self.checkExpr(x.handler, null) else try self.checkExpr(x.handler, inner);
        if (handler_is_error) {
            const fn_ctx = self.currentFn() orelse return inner;
            if (!fn_ctx.is_fallible) {
                try self.errf("E0601", x.span, "cannot propagate an error from `catch` in non-fallible function '{s}'", .{fn_ctx.name});
            }
            try self.checkErrorPropagation(x.handler, x.span, "`catch` handler");
        } else if (self.isErrorType(hty)) {
            const fn_ctx = self.currentFn() orelse return inner;
            if (!fn_ctx.is_fallible) {
                try self.errf("E0601", x.span, "cannot return an error from `catch` in non-fallible function '{s}'", .{fn_ctx.name});
            }
            try self.checkErrorPropagation(x.handler, spanOfExpr(x.handler), "`catch` handler");
        } else if (!empty_handler) {
            _ = try self.expectValue(x.handler, hty, inner, ast.exprSpan(x.handler));
        }
        return inner;
    }

    fn exprOrelse(self: *Checker, x: anytype) !TypeId {
        var op_ty = try self.checkExpr(x.operand, null);
        if (try self.autoPropagated(x.operand, op_ty)) |p| op_ty = p;
        const inner = self.optionalInner(op_ty) orelse {
            try self.errf("E0402", x.span, "`orelse` can only be applied to an optional value, found '{s}'; use `catch` for error unions", .{self.describe(op_ty)});
            _ = try self.checkExpr(x.fallback, null);
            return types.unknown_type;
        };
        _ = try self.checkExprExpected(x.fallback, inner);
        return inner;
    }

    fn exprUnwrap(self: *Checker, x: anytype) !TypeId {
        var op_ty = try self.checkExpr(x.operand, null);
        if (try self.autoPropagated(x.operand, op_ty)) |p| op_ty = p;
        if (self.optionalInner(op_ty)) |inner| return inner;
        try self.errf("E0402", x.span, "cannot use `.?` on non-optional type '{s}'", .{self.describe(op_ty)});
        return types.unknown_type;
    }

    // -- builtins -----------------------------------------------------------

    fn exprBuiltin(self: *Checker, x: anytype) !TypeId {
        const raw = x.name;
        const name = if (raw.len > 0 and raw[0] == '@') raw[1..] else raw;
        const args = x.args;
        if (std.mem.eql(u8, name, "print") or std.mem.eql(u8, name, "println")) {
            try self.expectNArgs(name, args, 1, x.span);
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_str);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "now_ns")) {
            // `@now_ns()` → CLOCK_MONOTONIC 纳秒（u64）。Z 里唯一读时间的手段
            // （M3-288 第 229 轮）：参考通道映射到 `zrt_now_ns()`，自举通道发
            // `clock_gettime` 的 syscall。
            try self.expectNArgs(name, args, 0, x.span);
            return self.t_u64;
        }
        if (std.mem.eql(u8, name, "print_i")) {
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_i64);
            try self.expectNArgs(name, args, 1, x.span);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "print_u")) {
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_u64);
            try self.expectNArgs(name, args, 1, x.span);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "print_f")) {
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_f64);
            try self.expectNArgs(name, args, 1, x.span);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "print_b")) {
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_bool);
            try self.expectNArgs(name, args, 1, x.span);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "print_ch")) {
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_char);
            try self.expectNArgs(name, args, 1, x.span);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "len")) {
            try self.expectNArgs(name, args, 1, x.span);
            if (args.len > 0) {
                const at = try self.checkExpr(args[0], null);
                if (self.elementTypeOf(at) == null and tagOf(self.ctx.get(at)) != .many_ptr) {
                    try self.errf("E0202", ast.exprSpan(args[0]), "`@len` expects a slice, array, str, or many-item pointer, found '{s}'", .{self.describe(at)});
                }
            }
            return self.t_usize;
        }
        if (std.mem.eql(u8, name, "sizeOf")) {
            if (x.type_arg) |tref| {
                // RFC-0007: `@sizeOf(T)` — the argument is a type (TypeRef).
                if (args.len != 0) {
                    try self.errf("E0202", x.span, "`@sizeOf` takes exactly one type argument", .{});
                }
                _ = try self.resolveType(tref, x.span);
                return self.t_usize;
            }
            try self.expectNArgs(name, args, 1, x.span);
            if (args.len > 0) {
                switch (args[0].*) {
                    .ident => |id| {
                        if (self.prim_map.get(id.name)) |_| {
                            // type name — already known
                        } else if (self.isUserTypeName(id.name)) {
                            // user type name
                        } else {
                            _ = try self.checkExpr(args[0], null);
                        }
                    },
                    else => _ = try self.checkExpr(args[0], null),
                }
            }
            return self.t_usize;
        }
        if (std.mem.eql(u8, name, "alloc")) {
            try self.expectNArgs(name, args, 1, x.span);
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_usize);
            return self.ctx.add(.{ .error_union = try self.ctx.add(.{ .many_ptr = self.t_u8 }) });
        }
        if (std.mem.eql(u8, name, "free")) {
            try self.expectNArgs(name, args, 2, x.span);
            if (args.len > 0) {
                const at = try self.checkExpr(args[0], null);
                const t = self.ctx.get(at);
                if (tagOf(t) != .many_ptr) {
                    try self.errf("E0202", ast.exprSpan(args[0]), "`@free` expects a many-item pointer, found '{s}'", .{self.describe(at)});
                }
            }
            if (args.len > 1) _ = try self.checkExprExpected(args[1], self.t_usize);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "panic")) {
            try self.expectNArgs(name, args, 1, x.span);
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_str);
            return self.t_void;
        }
        if (std.mem.eql(u8, name, "exit")) {
            try self.expectNArgs(name, args, 1, x.span);
            if (args.len > 0) _ = try self.checkExprExpected(args[0], self.t_i32);
            return self.t_void;
        }
        try self.errf("E0201", x.span, "unknown builtin '@{s}' (M1 builtins: @print @println @print_i @print_u @print_f @print_b @print_ch @alloc @free @panic @len @sizeOf @exit)", .{name});
        for (args) |a| _ = try self.checkExpr(a, null);
        return types.unknown_type;
    }

    fn expectNArgs(self: *Checker, name: []const u8, args: []const *ast.Expr, n: usize, span: Span) !void {
        if (args.len != n) {
            try self.errf("E0202", span, "builtin '@{s}' expects {d} argument(s), found {d}", .{ name, n, args.len });
        }
    }

    // -- control flow expressions ------------------------------------------

    fn exprIf(self: *Checker, x: *ast.IfExpr, expected: ?TypeId) !TypeId {
        var merged: TypeId = self.t_void;
        var have: bool = false;
        var any_nonvoid = false;
        var saw_branch = false;
        var all_diverge = true;
        for (x.branches) |br| {
            saw_branch = true;
            if (br.capture) |cap| {
                var cond_ty = try self.checkExpr(br.cond, null);
                if (try self.autoPropagated(br.cond, cond_ty)) |p| cond_ty = p;
                var inner: TypeId = types.unknown_type;
                if (self.optionalInner(cond_ty)) |t| {
                    inner = t;
                } else {
                    if (tagOf(self.ctx.get(cond_ty)) == .bool_) {
                        try self.errf("E0402", ast.exprSpan(br.cond), "`if` capture `|{s}|` requires an optional condition, found 'bool'; use `if (cond)`", .{cap});
                    } else {
                        try self.errf("E0402", ast.exprSpan(br.cond), "`if` capture `|{s}|` requires an optional condition, found '{s}'", .{ cap, self.describe(cond_ty) });
                    }
                }
                self.pushScope();
                defer self.popScope();
                _ = self.declareSymbol(cap, inner, false, .local, ast.exprSpan(br.cond)) catch null;
                const res = try self.checkBlock(br.then, expected);
                if (!res.diverges) all_diverge = false;
                try self.mergeArm(&merged, &have, &any_nonvoid, res, expected);
            } else {
                var cond_ty = try self.checkExpr(br.cond, null);
                if (try self.autoPropagated(br.cond, cond_ty)) |p| cond_ty = p;
                if (tagOf(self.ctx.get(cond_ty)) == .error_union) {
                    try self.errf("E0601", ast.exprSpan(br.cond), "unhandled error union value of type '{s}'; consume it with `try`, `catch`, or `match`", .{self.describe(cond_ty)});
                } else if (tagOf(self.ctx.get(cond_ty)) == .optional) {
                    try self.errf("E0202", ast.exprSpan(br.cond), "condition has type '{s}'; use `if (...) |v|` to handle the optional", .{self.describe(cond_ty)});
                } else {
                    _ = try self.expectValue(br.cond, cond_ty, self.t_bool, ast.exprSpan(br.cond));
                }
                const res = try self.checkBlock(br.then, expected);
                if (!res.diverges) all_diverge = false;
                try self.mergeArm(&merged, &have, &any_nonvoid, res, expected);
            }
        }
        if (x.else_block) |eb| {
            const res = try self.checkBlock(eb, expected);
            if (!res.diverges) all_diverge = false;
            try self.mergeArm(&merged, &have, &any_nonvoid, res, expected);
        } else {
            if (expected) |exp| {
                if (!self.isVoidLike(exp) and !self.isOptionalOrErrorLike(exp)) {
                    if (!any_nonvoid) {
                        // Branches are void statements; `if` used as a value without else.
                        try self.errf("E0202", x.span, "`if` expression without `else` has type 'void', but '{s}' was expected", .{self.describe(exp)});
                    }
                }
            }
            return self.t_void;
        }
        if (!have) {
            if (saw_branch and all_diverge) return types.unknown_type;
            return self.t_void;
        }
        return merged;
    }

    fn isOptionalOrErrorLike(self: *Checker, id: TypeId) bool {
        const tag = tagOf(self.ctx.get(id));
        return tag == .optional or tag == .error_union;
    }

    fn mergeArm(self: *Checker, merged: *TypeId, have: *bool, any_nonvoid: *bool, res: BlockResult, expected: ?TypeId) !void {
        if (res.diverges) return;
        var ty = res.ty;
        if (tagOf(self.ctx.get(ty)) == .comptime_int) ty = self.t_i32;
        if (tagOf(self.ctx.get(ty)) == .comptime_float) ty = self.t_f64;
        if (tagOf(self.ctx.get(ty)) != .void) any_nonvoid.* = true;
        if (!have.*) {
            merged.* = ty;
            have.* = true;
            return;
        }
        if (merged.* == ty) return;
        if (self.typesCompatible(merged.*, ty)) {
            if (tagOf(self.ctx.get(merged.*)) == .comptime_int) merged.* = ty;
            return;
        }
        // Allow one branch to be a plain value and another to be a propagated
        // error union (the whole if-expression is then fallible).
        if (expected) |exp| {
            const exp_tag = tagOf(self.ctx.get(exp));
            if (exp_tag == .error_union) {
                const inner = self.ctx.get(exp).error_union;
                if (self.typesCompatible(merged.*, inner) and tagOf(self.ctx.get(ty)) == .error_union) return;
                if (self.typesCompatible(ty, inner) and tagOf(self.ctx.get(merged.*)) == .error_union) {
                    merged.* = ty;
                    return;
                }
            }
        }
        try self.errf("E0202", .{}, "`if` branches have incompatible types '{s}' and '{s}'", .{ self.describe(merged.*), self.describe(ty) });
    }

    fn exprMatchErrorSet(self: *Checker, x: *ast.MatchExpr, ref: ErrRef, single_variant: ?[]const u8, expected: ?TypeId) !TypeId {
        var covered = std.ArrayList([]const u8).init(self.alloc);
        defer covered.deinit();
        var has_catch_all = false;
        var merged: TypeId = self.t_void;
        var have: bool = false;
        var any_nonvoid = false;
        var all_diverge = x.arms.len > 0;
        for (x.arms) |arm| {
            self.pushScope();
            defer self.popScope();
            switch (arm.pattern) {
                .variant => |p| {
                    try self.checkErrorMatchBinding(p, ref);
                    switch (ref) {
                        .set => |sname| {
                            if (self.prog.error_sets.get(sname)) |info| {
                                if (!info.contains(p.name)) {
                                    try self.errf("E0202", p.span, "error set '{s}' has no error '{s}'", .{ sname, p.name });
                                }
                            }
                        },
                        .variant => |v| {
                            if (v.set) |sname| {
                                if (self.prog.error_sets.get(sname)) |info| {
                                    if (!info.contains(p.name)) {
                                        try self.errf("E0202", p.span, "error set '{s}' has no error '{s}'", .{ sname, p.name });
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                    for (covered.items) |c| {
                        if (std.mem.eql(u8, c, p.name)) {
                            try self.errf("E0202", p.span, "duplicate match arm for error '.{s}'", .{p.name});
                        }
                    }
                    try covered.append(p.name);
                },
                .bind => |p| {
                    has_catch_all = true;
                    const sym = try self.declareSymbol(p.name, self.t_error, false, .local, p.span);
                    switch (ref) {
                        .set => |s| sym.err_set = s,
                        .variant => |v| sym.err_set = v.set,
                        else => sym.err_set = null,
                    }
                },
                .wildcard => has_catch_all = true,
                else => try self.errf("E0202", x.span, "this pattern is not valid for an error value; use '.variant_name', a binding, or an 'else'/'_' arm", .{}),
            }
            const res = try self.checkBlock(arm.body, expected);
            if (!res.diverges) all_diverge = false;
            try self.mergeArm(&merged, &have, &any_nonvoid, res, expected);
        }
        if (!has_catch_all) {
            switch (ref) {
                .any => try self.errf("E0608", x.span, "match on an inferred (`any`) error value requires an 'else' arm; M2-1 cannot prove exhaustiveness for inferred error sets", .{}),
                .set => |sname| {
                    if (self.prog.error_sets.get(sname)) |info| {
                        var missing = std.ArrayList(u8).init(self.alloc);
                        defer missing.deinit();
                        for (info.variants) |v| {
                            var is_covered = false;
                            for (covered.items) |c| {
                                if (std.mem.eql(u8, c, v.name)) {
                                    is_covered = true;
                                    break;
                                }
                            }
                            if (!is_covered) {
                                if (missing.items.len > 0) try missing.appendSlice(", ");
                                try missing.appendSlice(v.name);
                            }
                        }
                        if (missing.items.len > 0) {
                            try self.errf("E0608", x.span, "match on error set '{s}' is not exhaustive: missing error(s) {s}; add an 'else' arm or list every variant", .{ sname, missing.items });
                        }
                    }
                },
                .variant => |v| {
                    const req = single_variant orelse v.name;
                    var is_covered = false;
                    for (covered.items) |c| {
                        if (std.mem.eql(u8, c, req)) {
                            is_covered = true;
                            break;
                        }
                    }
                    if (!is_covered) {
                        try self.errf("E0608", x.span, "match on 'error.{s}' is not exhaustive; add a '.{s}' arm or an 'else' arm", .{ req, req });
                    }
                },
                .none => try self.errf("E0608", x.span, "cannot determine the error value's set; add an 'else' arm", .{}),
            }
        }
        if (!have) {
            if (all_diverge) return types.unknown_type;
            return self.t_void;
        }
        return merged;
    }

    fn exprMatch(self: *Checker, x: *ast.MatchExpr, expected: ?TypeId) !TypeId {
        // `match error.NAME { ... }` — a single-error value; exhaustiveness is
        // against that one error (RFC-0002 §"穷尽 match").
        if (self.errorLitOf(x.subject)) |vname| {
            _ = try self.checkExpr(x.subject, null);
            const ref = try self.errRefOfMatchVariant(vname, ast.exprSpan(x.subject));
            return self.exprMatchErrorSet(x, ref, vname, expected);
        }
        var subject_ty = try self.checkExpr(x.subject, null);
        if (self.isErrorType(subject_ty)) {
            return self.exprMatchErrorSet(x, self.errRefOfExpr(x.subject), null, expected);
        }
        const subj_tag = tagOf(self.ctx.get(subject_ty));
        if (subj_tag == .error_union) {
            subject_ty = self.ctx.get(subject_ty).error_union;
        } else if (subj_tag == .optional) {
            subject_ty = self.ctx.get(subject_ty).optional;
        }
        const enum_info: ?*types.EnumInfo = blk: {
            const t = self.ctx.get(subject_ty);
            if (tagOf(t) == .named) break :blk self.prog.enums.get(t.named);
            break :blk null;
        };
        var covered = std.ArrayList([]const u8).init(self.alloc);
        defer covered.deinit();
        var has_catch_all = false;
        var merged: TypeId = self.t_void;
        var have: bool = false;
        var any_nonvoid = false;
        var all_diverge = x.arms.len > 0;
        for (x.arms) |arm| {
            self.pushScope();
            defer self.popScope();
            switch (arm.pattern) {
                .variant => |p| {
                    if (enum_info) |en| {
                        var found: ?types.VariantInfo = null;
                        for (en.variants) |v| {
                            if (std.mem.eql(u8, v.name, p.name)) {
                                found = v;
                                break;
                            }
                        }
                        if (found) |v| {
                            for (covered.items) |c| {
                                if (std.mem.eql(u8, c, p.name)) {
                                    try self.errf("E0202", p.span, "duplicate match arm for variant '.{s}'", .{p.name});
                                }
                            }
                            try covered.append(p.name);
                            if (v.payload) |pt| {
                                if (p.binding) |b| {
                                    _ = try self.declareSymbol(b, pt, false, .local, p.span);
                                } else {
                                    try self.errf("E0202", p.span, "variant '.{s}' has a payload; bind it with '.{s}(value)'", .{ p.name, p.name });
                                }
                            } else if (p.binding != null) {
                                try self.errf("E0202", p.span, "variant '.{s}' has no payload; use '.{s}'", .{ p.name, p.name });
                            }
                        } else {
                            try self.errf("E0202", p.span, "enum '{s}' has no variant '.{s}'", .{ en.name, p.name });
                        }
                    } else {
                        try self.errf("E0202", p.span, "variant pattern '.{s}' requires an enum subject, found '{s}'", .{ p.name, self.describe(subject_ty) });
                    }
                },
                .bind => |p| {
                    has_catch_all = true;
                    _ = try self.declareSymbol(p.name, subject_ty, false, .local, p.span);
                },
                .wildcard => has_catch_all = true,
                .int_lit => |p| {
                    if (!self.isIntegerType(subject_ty)) {
                        try self.errf("E0202", p.span, "integer pattern requires an integer subject, found '{s}'", .{self.describe(subject_ty)});
                    }
                    _ = p.value;
                },
                .bool_lit => |p| {
                    _ = p.value;
                    if (tagOf(self.ctx.get(subject_ty)) != .bool_) {
                        try self.errf("E0202", p.span, "bool pattern requires a bool subject, found '{s}'", .{self.describe(subject_ty)});
                    }
                },
                .string_lit => |p| {
                    _ = p.text;
                    if (tagOf(self.ctx.get(subject_ty)) != .str) {
                        try self.errf("E0202", p.span, "string pattern requires a str subject, found '{s}'", .{self.describe(subject_ty)});
                    }
                },
            }
            const res = try self.checkBlock(arm.body, expected);
            if (!res.diverges) all_diverge = false;
            try self.mergeArm(&merged, &have, &any_nonvoid, res, expected);
        }
        if (enum_info) |en| {
            if (!has_catch_all) {
                for (en.variants) |v| {
                    var is_covered = false;
                    for (covered.items) |c| {
                        if (std.mem.eql(u8, c, v.name)) {
                            is_covered = true;
                            break;
                        }
                    }
                    if (!is_covered) {
                        try self.errf("E0202", x.span, "match on enum '{s}' is not exhaustive: missing variant '.{s}'; add an 'else' arm or list every variant", .{ en.name, v.name });
                    }
                }
            }
        } else if (subj_tag == .error_union) {
            if (!has_catch_all) {
                try self.errf("E0202", x.span, "match on a fallible value requires an 'else' arm in M1", .{});
            }
        } else if (x.arms.len == 0) {
            try self.errf("E0202", x.span, "match expression requires at least one arm", .{});
        }
        if (!have) {
            if (all_diverge) return types.unknown_type;
            return self.t_void;
        }
        return merged;
    }
};

// ---------------------------------------------------------------------------
// Free helpers
// ---------------------------------------------------------------------------

/// Best-effort function name for spawn/detach diagnostics.
fn simpleCalleeName(e: *const ast.Expr) []const u8 {
    return switch (e.*) {
        .ident => |x| x.name,
        .field => |x| x.name,
        else => "<expr>",
    };
}

/// True when the expression is a structured-concurrency `scope { ... }` block.
fn isScopeExpr(e: *const ast.Expr) bool {
    return switch (e.*) {
        .scope_block => true,
        else => false,
    };
}

/// `<TypeRef>.mutable` when the ref is `&T`/`&mut T`/`*T`/`*mut T`.
fn typeRefPtrMutable(ref: *const ast.TypeRef) ?bool {
    return switch (ref.*) {
        .ptr => |p| p.mutable,
        .raw_ptr => |p| p.mutable,
        else => null,
    };
}

/// True when a source type mentions `Self` anywhere (RFC-0006 E0706 checks).
fn typeRefContainsSelf(ref: *const ast.TypeRef) bool {
    return switch (ref.*) {
        .named => |n| blk: {
            if (std.mem.eql(u8, n.name, "Self")) break :blk true;
            for (n.args) |a| {
                if (typeRefContainsSelf(a)) break :blk true;
            }
            break :blk false;
        },
        .int_lit => false,
        .array_param => |ap| typeRefContainsSelf(ap.elem),
        .slice => |c| typeRefContainsSelf(c),
        .many_ptr => |c| typeRefContainsSelf(c),
        .inferred_array => |c| typeRefContainsSelf(c),
        .optional => |c| typeRefContainsSelf(c),
        .error_union => |c| typeRefContainsSelf(c),
        .array => |a| typeRefContainsSelf(a.elem),
        .error_set_union => |x| typeRefContainsSelf(x.payload),
        .ptr => |p| typeRefContainsSelf(p.child),
        .raw_ptr => |p| typeRefContainsSelf(p.child),
        .func => |f| blk: {
            for (f.params) |p| {
                if (typeRefContainsSelf(p)) break :blk true;
            }
            if (f.ret) |r| {
                if (typeRefContainsSelf(r)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn spanOfExpr(e: *const ast.Expr) Span {
    return ast.exprSpan(e);
}

fn lastSegment(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '.')) |i| return path[i + 1 ..];
    return path;
}

fn importAliasOfExpr(e: *ast.Expr) ?[]const u8 {
    return switch (e.*) {
        .ident => |id| blk: {
            // `error` is not a module; `std` alone is not an alias in M1.
            if (std.mem.eql(u8, id.name, "error")) break :blk null;
            if (std.mem.eql(u8, id.name, "std")) break :blk null;
            break :blk id.name;
        },
        else => null,
    };
}

fn derefChild(t: types.Type) ?TypeId {
    return switch (t) {
        .ptr => |p| p.child,
        .raw_ptr => |p| p.child,
        .many_ptr => |c| c,
        else => null,
    };
}

fn valueExpectedId(self: *Checker, expected: TypeId) ?TypeId {
    const t = self.ctx.get(expected);
    return switch (std.meta.activeTag(t)) {
        .error_union => t.error_union,
        .optional => t.optional,
        else => expected,
    };
}

// ===========================================================================
// Unit tests
//
// The parser is developed concurrently by the frontend teammate, so the tests
// below construct `ast.File`s by hand. `runChecked` runs the checker and hands
// back the diagnostic bag; positive tests run `check` inline so they can
// inspect the produced `types.Program`.
// ===========================================================================

const testing = std.testing;

fn tspan(line: u32) Span {
    return .{ .line = line, .col = 1, .len = 1 };
}

// -- expression helpers -----------------------------------------------------

fn makeExpr(alloc: std.mem.Allocator, node: ast.Expr) !*ast.Expr {
    const p = try alloc.create(ast.Expr);
    p.* = node;
    return p;
}

fn makeType(alloc: std.mem.Allocator, node: ast.TypeRef) !*ast.TypeRef {
    const p = try alloc.create(ast.TypeRef);
    p.* = node;
    return p;
}

fn makeStmt(alloc: std.mem.Allocator, node: ast.Stmt) !*ast.Stmt {
    const p = try alloc.create(ast.Stmt);
    p.* = node;
    return p;
}

fn named(alloc: std.mem.Allocator, name: []const u8) !*ast.TypeRef {
    return makeType(alloc, .{ .named = .{ .name = name } });
}

fn namedArgs(alloc: std.mem.Allocator, name: []const u8, args: []const *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .named = .{ .name = name, .args = args } });
}

fn refOf(alloc: std.mem.Allocator, child: *ast.TypeRef, mutable: bool) !*ast.TypeRef {
    return makeType(alloc, .{ .ptr = .{ .child = child, .mutable = mutable } });
}

fn funcTyRef(alloc: std.mem.Allocator, params: []const *ast.TypeRef, ret: ?*ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .func = .{ .params = params, .ret = ret } });
}

fn rawPtrOf(alloc: std.mem.Allocator, child: *ast.TypeRef, mutable: bool) !*ast.TypeRef {
    return makeType(alloc, .{ .raw_ptr = .{ .child = child, .mutable = mutable } });
}

fn manyPtrOf(alloc: std.mem.Allocator, child: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .many_ptr = child });
}

fn sliceOf(alloc: std.mem.Allocator, child: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .slice = child });
}

fn arrayOf(alloc: std.mem.Allocator, len: u64, child: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .array = .{ .len = len, .elem = child } });
}

fn inferredArrayOf(alloc: std.mem.Allocator, child: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .inferred_array = child });
}

fn optOf(alloc: std.mem.Allocator, child: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .optional = child });
}

fn errSetUnionOf(alloc: std.mem.Allocator, set: []const u8, payload: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .error_set_union = .{ .set = set, .payload = payload } });
}

fn errOf(alloc: std.mem.Allocator, child: *ast.TypeRef) !*ast.TypeRef {
    return makeType(alloc, .{ .error_union = child });
}

fn intLit(alloc: std.mem.Allocator, n: i64) !*ast.Expr {
    const text = try std.fmt.allocPrint(alloc, "{d}", .{n});
    return makeExpr(alloc, .{ .int_lit = .{ .text = text, .span = tspan(1) } });
}

fn floatLit(alloc: std.mem.Allocator, text: []const u8) !*ast.Expr {
    return makeExpr(alloc, .{ .float_lit = .{ .text = text, .span = tspan(1) } });
}

fn strLit(alloc: std.mem.Allocator, text: []const u8) !*ast.Expr {
    return makeExpr(alloc, .{ .string_lit = .{ .text = text, .span = tspan(1) } });
}

fn boolLit(alloc: std.mem.Allocator, v: bool) !*ast.Expr {
    return makeExpr(alloc, .{ .bool_lit = .{ .value = v, .span = tspan(1) } });
}

fn nullLit(alloc: std.mem.Allocator) !*ast.Expr {
    return makeExpr(alloc, .{ .null_lit = .{ .span = tspan(1) } });
}

fn ident(alloc: std.mem.Allocator, name: []const u8) !*ast.Expr {
    return makeExpr(alloc, .{ .ident = .{ .name = name, .span = tspan(1) } });
}

fn selfRef(alloc: std.mem.Allocator) !*ast.Expr {
    return makeExpr(alloc, .{ .self_ref = .{ .span = tspan(1) } });
}

fn fieldExpr(alloc: std.mem.Allocator, obj: *ast.Expr, name: []const u8) !*ast.Expr {
    return makeExpr(alloc, .{ .field = .{ .obj = obj, .name = name, .span = tspan(1) } });
}

fn indexExpr(alloc: std.mem.Allocator, obj: *ast.Expr, idx: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .index = .{ .obj = obj, .index = idx, .span = tspan(1) } });
}

fn sliceExpr(alloc: std.mem.Allocator, obj: *ast.Expr, start: ?*ast.Expr, end: ?*ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .slice_expr = .{ .obj = obj, .start = start, .end = end, .span = tspan(1) } });
}

fn callExpr(alloc: std.mem.Allocator, callee: *ast.Expr, args: []const *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .call = .{ .callee = callee, .args = args, .span = tspan(1) } });
}

fn callExprT(alloc: std.mem.Allocator, callee: *ast.Expr, type_args: []const *ast.TypeRef, args: []const *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .call = .{ .callee = callee, .args = args, .type_args = type_args, .span = tspan(1) } });
}

fn unaryExpr(alloc: std.mem.Allocator, op: ast.UnaryOp, operand: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .unary = .{ .op = op, .operand = operand, .span = tspan(1) } });
}

fn binaryExpr(alloc: std.mem.Allocator, op: ast.BinaryOp, lhs: *ast.Expr, rhs: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs, .span = tspan(1) } });
}

fn fieldInit(alloc: std.mem.Allocator, name: []const u8, value: *ast.Expr) !ast.FieldInit {
    _ = alloc;
    return .{ .name = name, .value = value, .span = tspan(1) };
}

fn structInitExpr(alloc: std.mem.Allocator, type_name: []const u8, fields: []const ast.FieldInit) !*ast.Expr {
    return makeExpr(alloc, .{ .struct_init = .{ .type_name = type_name, .fields = fields, .span = tspan(1) } });
}

fn structInitExprT(alloc: std.mem.Allocator, type_name: []const u8, type_args: []const *ast.TypeRef, fields: []const ast.FieldInit) !*ast.Expr {
    return makeExpr(alloc, .{ .struct_init = .{ .type_name = type_name, .type_args = type_args, .fields = fields, .span = tspan(1) } });
}

fn arrayLitExpr(alloc: std.mem.Allocator, ty_ref: ?*ast.TypeRef, elems: []const *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .array_lit = .{ .ty = ty_ref, .elems = elems, .span = tspan(1) } });
}

fn enumLitExpr(alloc: std.mem.Allocator, name: []const u8, payload: ?*ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .enum_lit = .{ .name = name, .payload = payload, .span = tspan(1) } });
}

fn castExpr(alloc: std.mem.Allocator, operand: *ast.Expr, ty_ref: *ast.TypeRef) !*ast.Expr {
    return makeExpr(alloc, .{ .cast = .{ .operand = operand, .ty = ty_ref, .span = tspan(1) } });
}

fn tryExpr(alloc: std.mem.Allocator, operand: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .try_expr = .{ .operand = operand, .span = tspan(1) } });
}

fn tryBlockExpr(alloc: std.mem.Allocator, block_ptr: *ast.Block, error_set: ?[]const u8) !*ast.Expr {
    return makeExpr(alloc, .{ .try_block = .{ .block = block_ptr, .error_set = error_set, .span = tspan(1) } });
}

fn catchExpr(alloc: std.mem.Allocator, operand: *ast.Expr, binding: ?[]const u8, handler: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .catch_expr = .{ .operand = operand, .binding = binding, .handler = handler, .span = tspan(1) } });
}

fn orelseExpr(alloc: std.mem.Allocator, operand: *ast.Expr, fallback: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .orelse_expr = .{ .operand = operand, .fallback = fallback, .span = tspan(1) } });
}

fn unwrapExpr(alloc: std.mem.Allocator, operand: *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .unwrap = .{ .operand = operand, .span = tspan(1) } });
}

fn builtinExpr(alloc: std.mem.Allocator, name: []const u8, args: []const *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .builtin = .{ .name = name, .args = args, .span = tspan(1) } });
}

fn builtinExprT(alloc: std.mem.Allocator, name: []const u8, type_arg: ?*ast.TypeRef, args: []const *ast.Expr) !*ast.Expr {
    return makeExpr(alloc, .{ .builtin = .{ .name = name, .args = args, .type_arg = type_arg, .span = tspan(1) } });
}

fn blockExpr(alloc: std.mem.Allocator, block_ptr: *ast.Block) !*ast.Expr {
    return makeExpr(alloc, .{ .block = block_ptr });
}

fn unsafeBlockExpr(alloc: std.mem.Allocator, block_ptr: *ast.Block) !*ast.Expr {
    return makeExpr(alloc, .{ .unsafe_block = .{ .block = block_ptr, .span = tspan(1) } });
}

fn scopeBlockExpr(alloc: std.mem.Allocator, body: *ast.Block) !*ast.Expr {
    return makeExpr(alloc, .{ .scope_block = .{ .body = body, .span = tspan(1) } });
}

fn spawnStmt(alloc: std.mem.Allocator, callee: *ast.Expr, detach: bool) !*ast.Stmt {
    return makeStmt(alloc, .{ .spawn_stmt = .{ .callee = callee, .detach = detach, .span = tspan(1) } });
}

fn ifExpr(alloc: std.mem.Allocator, branches: []const ast.IfExpr.Branch, else_block: ?*ast.Block) !*ast.Expr {
    const p = try alloc.create(ast.IfExpr);
    p.* = .{ .branches = branches, .else_block = else_block, .span = tspan(1) };
    return makeExpr(alloc, .{ .if_expr = p });
}

fn ifBranch(cond: *ast.Expr, capture: ?[]const u8, then: *ast.Block) ast.IfExpr.Branch {
    return .{ .cond = cond, .capture = capture, .then = then };
}

fn matchExpr(alloc: std.mem.Allocator, subject: *ast.Expr, arms: []const ast.MatchExpr.Arm) !*ast.Expr {
    const p = try alloc.create(ast.MatchExpr);
    p.* = .{ .subject = subject, .arms = arms, .span = tspan(1) };
    return makeExpr(alloc, .{ .match_expr = p });
}

fn variantArm(name: []const u8, binding: ?[]const u8, body: *ast.Block) ast.MatchExpr.Arm {
    return .{ .pattern = .{ .variant = .{ .name = name, .binding = binding, .span = tspan(1) } }, .body = body };
}

fn wildcardArm(body: *ast.Block) ast.MatchExpr.Arm {
    return .{ .pattern = .{ .wildcard = .{ .span = tspan(1) } }, .body = body };
}

// -- statement / declaration helpers ---------------------------------------

fn mkBlock(alloc: std.mem.Allocator, stmts: []const *ast.Stmt, tail: ?*ast.Expr) !*ast.Block {
    const p = try alloc.create(ast.Block);
    p.* = .{ .stmts = stmts, .tail = tail, .span = tspan(1) };
    return p;
}

fn letStmt(alloc: std.mem.Allocator, name: []const u8, ty_ref: ?*ast.TypeRef, init: ?*ast.Expr, is_var: bool) !*ast.Stmt {
    return makeStmt(alloc, .{ .let_decl = .{ .name = name, .ty = ty_ref, .init = init, .is_var = is_var, .span = tspan(1) } });
}

fn exprStmt(alloc: std.mem.Allocator, expr: *ast.Expr) !*ast.Stmt {
    return makeStmt(alloc, .{ .expr_stmt = .{ .expr = expr, .span = tspan(1) } });
}

fn assignStmt(alloc: std.mem.Allocator, target: *ast.Expr, value: *ast.Expr) !*ast.Stmt {
    return makeStmt(alloc, .{ .assign = .{ .target = target, .op = .assign, .value = value, .span = tspan(1) } });
}

fn returnStmt(alloc: std.mem.Allocator, value: ?*ast.Expr) !*ast.Stmt {
    return makeStmt(alloc, .{ .return_stmt = .{ .value = value, .span = tspan(1) } });
}

fn breakStmt(alloc: std.mem.Allocator) !*ast.Stmt {
    return makeStmt(alloc, .{ .break_stmt = .{ .span = tspan(1) } });
}

fn continueStmt(alloc: std.mem.Allocator) !*ast.Stmt {
    return makeStmt(alloc, .{ .continue_stmt = .{ .span = tspan(1) } });
}

fn deferStmt(alloc: std.mem.Allocator, body: *ast.Stmt) !*ast.Stmt {
    return makeStmt(alloc, .{ .defer_stmt = .{ .body = body, .span = tspan(1) } });
}

fn whileStmt(alloc: std.mem.Allocator, cond: *ast.Expr, body: *ast.Block) !*ast.Stmt {
    return makeStmt(alloc, .{ .while_stmt = .{ .cond = cond, .body = body, .span = tspan(1) } });
}

fn forStmt(alloc: std.mem.Allocator, binding: []const u8, iter: *ast.Expr, body: *ast.Block) !*ast.Stmt {
    return makeStmt(alloc, .{ .for_stmt = .{ .binding = binding, .iter = iter, .body = body, .span = tspan(1) } });
}

fn blockStmt(alloc: std.mem.Allocator, block_ptr: *ast.Block) !*ast.Stmt {
    return makeStmt(alloc, .{ .block_stmt = .{ .block = block_ptr, .span = tspan(1) } });
}

fn paramDecl(name: []const u8, ty_ref: *ast.TypeRef) ast.Param {
    return .{ .name = name, .ty = ty_ref, .is_mut = false, .is_self = false, .span = tspan(1) };
}

fn mutParamDecl(name: []const u8, ty_ref: *ast.TypeRef) ast.Param {
    return .{ .name = name, .ty = ty_ref, .is_mut = true, .is_self = false, .span = tspan(1) };
}

fn selfParam(ty_ref: *ast.TypeRef) ast.Param {
    return .{ .name = "self", .ty = ty_ref, .is_mut = false, .is_self = true, .span = tspan(1) };
}

fn fnDeclEx(alloc: std.mem.Allocator, name: []const u8, params: []const ast.Param, ret: ?*ast.TypeRef, body: ?*ast.Block, visibility: ast.Visibility, generics: []const ast.GenericParam, attrs: []const []const u8) !*ast.FnDecl {
    const p = try alloc.create(ast.FnDecl);
    p.* = .{
        .name = name,
        .params = params,
        .ret = ret,
        .body = body,
        .visibility = visibility,
        .generics = generics,
        .attrs = attrs,
        .span = tspan(1),
    };
    return p;
}

fn fnDecl(alloc: std.mem.Allocator, name: []const u8, params: []const ast.Param, ret: ?*ast.TypeRef, body: ?*ast.Block) !*ast.FnDecl {
    return fnDeclEx(alloc, name, params, ret, body, .private, &.{}, &.{});
}

fn pubFnDecl(alloc: std.mem.Allocator, name: []const u8, params: []const ast.Param, ret: ?*ast.TypeRef, body: ?*ast.Block) !*ast.FnDecl {
    return fnDeclEx(alloc, name, params, ret, body, .public, &.{}, &.{});
}

fn genericFnDecl(alloc: std.mem.Allocator, name: []const u8, generics: []const ast.GenericParam, params: []const ast.Param, ret: ?*ast.TypeRef, body: ?*ast.Block) !*ast.FnDecl {
    return fnDeclEx(alloc, name, params, ret, body, .public, generics, &.{});
}

fn fieldDecl(alloc: std.mem.Allocator, name: []const u8, ty_ref: *ast.TypeRef) ast.FieldDecl {
    _ = alloc;
    return .{ .name = name, .ty = ty_ref, .span = tspan(1) };
}

fn structDeclEx(alloc: std.mem.Allocator, kind: ast.AggregateKind, name: []const u8, fields: []const ast.FieldDecl, methods: []const *ast.FnDecl) !*ast.StructDecl {
    const p = try alloc.create(ast.StructDecl);
    p.* = .{ .kind = kind, .name = name, .fields = fields, .methods = methods, .span = tspan(1) };
    return p;
}

fn sharedAggDecl(alloc: std.mem.Allocator, kind: ast.AggregateKind, name: []const u8, fields: []const ast.FieldDecl, is_shared: bool) !*ast.StructDecl {
    const d = try structDeclEx(alloc, kind, name, fields, &.{});
    d.is_shared = is_shared;
    return d;
}

fn namedShared(alloc: std.mem.Allocator, name: []const u8) !*ast.TypeRef {
    return makeType(alloc, .{ .named = .{ .name = name, .shared = true } });
}

fn errVariant(name: []const u8) ast.ErrorVariant {
    return .{ .name = name, .span = tspan(1) };
}

fn errorSetDeclEx(alloc: std.mem.Allocator, name: []const u8, visibility: ast.Visibility, variants: []const ast.ErrorVariant) !*ast.ErrorSetDecl {
    const p = try alloc.create(ast.ErrorSetDecl);
    p.* = .{ .name = name, .visibility = visibility, .variants = variants, .span = tspan(1) };
    return p;
}

fn errorSetDecl(alloc: std.mem.Allocator, name: []const u8, variants: []const ast.ErrorVariant) !*ast.ErrorSetDecl {
    return errorSetDeclEx(alloc, name, .private, variants);
}

fn enumDecl(alloc: std.mem.Allocator, name: []const u8, variants: []const ast.EnumVariant) !*ast.EnumDecl {
    const p = try alloc.create(ast.EnumDecl);
    p.* = .{ .name = name, .variants = variants, .span = tspan(1) };
    return p;
}

fn enumVariant(alloc: std.mem.Allocator, name: []const u8, payload: ?*ast.TypeRef) ast.EnumVariant {
    _ = alloc;
    return .{ .name = name, .payload = payload, .span = tspan(1) };
}

fn interfaceDecl(alloc: std.mem.Allocator, name: []const u8, methods: []const *ast.FnDecl) !*ast.InterfaceDecl {
    const p = try alloc.create(ast.InterfaceDecl);
    p.* = .{ .name = name, .methods = methods, .span = tspan(1) };
    return p;
}

fn implDecl(alloc: std.mem.Allocator, interface: []const u8, target: []const u8, methods: []const *ast.FnDecl) !*ast.ImplDecl {
    const p = try alloc.create(ast.ImplDecl);
    p.* = .{ .interface = interface, .target = target, .methods = methods, .span = tspan(1) };
    return p;
}

fn constDecl(alloc: std.mem.Allocator, name: []const u8, ty_ref: ?*ast.TypeRef, value: *ast.Expr) !*ast.ConstDecl {
    const p = try alloc.create(ast.ConstDecl);
    p.* = .{ .name = name, .ty = ty_ref, .value = value, .span = tspan(1) };
    return p;
}

fn genericParam(name: []const u8, constraints: []const []const u8) ast.GenericParam {
    return .{ .name = name, .constraints = constraints };
}

fn importDecl(module: []const u8, alias: ?[]const u8) ast.ImportDecl {
    return .{ .module = module, .alias = alias, .span = tspan(1) };
}

fn mkFile(alloc: std.mem.Allocator, module: []const u8, imports: []const ast.ImportDecl, items: []const ast.Item) !ast.File {
    _ = alloc;
    return .{ .module = module, .imports = imports, .items = items, .span = tspan(1) };
}

// -- run helpers ------------------------------------------------------------

fn runChecked(arena: *std.heap.ArenaAllocator, file: *ast.File) !diag.DiagBag {
    const alloc = arena.allocator();
    var ctx = try types.TypeCtx.init(alloc);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(alloc);
    var prog = try check(alloc, &ctx, file, &diags);
    defer prog.deinit();
    return diags;
}

fn comptimeConstInt(prog: *types.Program, file: *ast.File, name: []const u8) i128 {
    for (file.items) |item| switch (item) {
        .const_decl => |cd| {
            if (std.mem.eql(u8, cd.name, name)) {
                return prog.comptime_values.get(cd.value).?.int_value;
            }
        },
        else => {},
    };
    @panic("const not found");
}

fn expectClean(diags: *const diag.DiagBag) !void {
    if (diags.error_count != 0) {
        for (diags.items.items) |d| {
            std.debug.print("unexpected diagnostic {s}: {s}\n", .{ d.code, d.message });
        }
    }
    try testing.expectEqual(@as(usize, 0), diags.error_count);
}

fn countCode(diags: *const diag.DiagBag, code: []const u8) usize {
    var n: usize = 0;
    for (diags.items.items) |d| {
        if (std.mem.eql(u8, d.code, code)) n += 1;
    }
    return n;
}

fn expectCodeCount(diags: *const diag.DiagBag, code: []const u8, want: usize) !void {
    const got = countCode(diags, code);
    if (got != want) {
        std.debug.print("expected {d} x {s}, got {d}; diagnostics:\n", .{ want, code, got });
        for (diags.items.items) |d| {
            std.debug.print("  [{s}] {s} @ {d}:{d}\n", .{ d.code, d.message, d.span.line, d.span.col });
        }
    }
    try testing.expectEqual(want, got);
}

fn expectDiagContains(diags: *const diag.DiagBag, code: []const u8, needle: []const u8) !void {
    for (diags.items.items) |d| {
        if (std.mem.eql(u8, d.code, code) and std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    std.debug.print("no {s} diagnostic containing '{s}':\n", .{ code, needle });
    for (diags.items.items) |d| std.debug.print("  [{s}] {s}\n", .{ d.code, d.message });
    return error.TestExpectedEqual;
}

// -- smoke test: forces analysis of the full checker ------------------------

test "smoke: minimal program is accepted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body = try mkBlock(a, &.{
        try exprStmt(a, try builtinExpr(a, "@println", &.{try strLit(a, "hello")})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

fn checkMain(arena: *std.heap.ArenaAllocator, body: *ast.Block) !diag.DiagBag {
    const a = arena.allocator();
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    return runChecked(arena, &file);
}

fn i32T(alloc: std.mem.Allocator) !*ast.TypeRef {
    return named(alloc, "i32");
}

fn errSetFile(alloc: std.mem.Allocator, sets: []const *ast.ErrorSetDecl, fns: []const *ast.FnDecl) !ast.File {
    var items = std.ArrayList(ast.Item).init(alloc);
    for (sets) |sd| try items.append(.{ .error_set_decl = sd });
    for (fns) |fd| try items.append(.{ .fn_decl = fd });
    return .{ .module = "main", .imports = &.{}, .items = try items.toOwnedSlice(), .span = tspan(1) };
}

test "positive: Program is fully populated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const add_method = try fnDecl(a, "add", &.{
        selfParam(try refOf(a, try named(a, "Counter"), true)),
        paramDecl("n", try i32T(a)),
    }, null, try mkBlock(a, &.{
        try assignStmt(a, try fieldExpr(a, try selfRef(a), "value"), try binaryExpr(a, .add, try fieldExpr(a, try selfRef(a), "value"), try ident(a, "n"))),
    }, null));

    const counter = try structDeclEx(a, .struct_, "Counter", &.{
        fieldDecl(a, "value", try i32T(a)),
    }, &.{add_method});

    const area_iface = try fnDeclEx(a, "area", &.{selfParam(try refOf(a, try named(a, "Self"), false))}, try named(a, "f64"), null, .private, &.{}, &.{});
    const shape = try interfaceDecl(a, "Shape", &.{area_iface});

    const area_impl = try fnDecl(a, "area", &.{selfParam(try refOf(a, try named(a, "Counter"), false))}, try named(a, "f64"), try mkBlock(a, &.{
        try returnStmt(a, try floatLit(a, "0.0")),
    }, null));
    const impl = try implDecl(a, "Shape", "Counter", &.{area_impl});

    const op = try enumDecl(a, "Op", &.{
        enumVariant(a, "add", null),
        enumVariant(a, "sub", null),
        enumVariant(a, "number", try i32T(a)),
    });

    const max_const = try constDecl(a, "MAX", try named(a, "usize"), try intLit(a, 10));

    const find_fn = try fnDecl(a, "find", &.{}, try optOf(a, try named(a, "usize")), try mkBlock(a, &.{
        try returnStmt(a, try nullLit(a)),
    }, null));

    const safe_div = try fnDecl(a, "safe_div", &.{ paramDecl("a", try i32T(a)), paramDecl("b", try i32T(a)) }, try errOf(a, try i32T(a)), try mkBlock(a, &.{
        try exprStmt(a, try ifExpr(a, &.{ifBranch(try binaryExpr(a, .eq, try ident(a, "b"), try intLit(a, 0)), null, try mkBlock(a, &.{
            try returnStmt(a, try ident(a, "error.divide_by_zero")),
        }, null))}, null)),
        try returnStmt(a, try binaryExpr(a, .div, try ident(a, "a"), try ident(a, "b"))),
    }, null));

    const test_fn = try fnDeclEx(a, "test_add", &.{}, null, try mkBlock(a, &.{}, null), .private, &.{}, &.{"test"});

    const main_body = try mkBlock(a, &.{
        try letStmt(a, "c", null, try structInitExpr(a, "Counter", &.{try fieldInit(a, "value", try intLit(a, 0))}), true),
        try exprStmt(a, try callExpr(a, try fieldExpr(a, try ident(a, "c"), "add"), &.{try intLit(a, 1)})),
        try letStmt(a, "r", null, try catchExpr(a, try callExpr(a, try ident(a, "safe_div"), &.{ try intLit(a, 10), try intLit(a, 2) }), "e", try blockExpr(a, try mkBlock(a, &.{
            try returnStmt(a, null),
        }, null))), false),
        try letStmt(a, "maybe", null, try callExpr(a, try ident(a, "find"), &.{}), false),
        try exprStmt(a, try ifExpr(a, &.{ifBranch(try ident(a, "maybe"), "idx", try mkBlock(a, &.{
            try exprStmt(a, try callExpr(a, try fieldExpr(a, try ident(a, "c"), "add"), &.{try castExpr(a, try ident(a, "idx"), try i32T(a))})),
        }, null))}, null)),
    }, null);

    const main_fn = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body);

    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = counter },
        .{ .enum_decl = op },
        .{ .interface_decl = shape },
        .{ .impl_decl = impl },
        .{ .const_decl = max_const },
        .{ .fn_decl = find_fn },
        .{ .fn_decl = safe_div },
        .{ .fn_decl = main_fn },
        .{ .fn_decl = test_fn },
    });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    try testing.expect(prog.main_fn != null);
    try testing.expectEqualStrings("main", prog.main_fn.?.name);
    try testing.expect(prog.fn_sigs.contains("main"));
    try testing.expect(prog.fn_sigs.contains("safe_div"));
    try testing.expect(prog.fn_sigs.contains("find"));
    try testing.expect(prog.fn_sigs.contains("Counter.add"));
    try testing.expect(prog.fn_sigs.contains("Counter.area"));

    const counter_info = prog.aggregates.get("Counter").?;
    try testing.expectEqual(@as(usize, 1), counter_info.fields.len);
    try testing.expectEqualStrings("value", counter_info.fields[0].name);
    try testing.expect(counter_info.methods.contains("add"));
    try testing.expect(counter_info.methods.contains("area"));

    const enum_info = prog.enums.get("Op").?;
    try testing.expectEqual(@as(usize, 3), enum_info.variants.len);
    try testing.expectEqual(@as(u32, 0), enum_info.variants[0].tag);
    try testing.expectEqual(@as(u32, 2), enum_info.variants[2].tag);
    try testing.expect(enum_info.variants[2].payload != null);

    const iface_info = prog.interfaces.get("Shape").?;
    try testing.expect(iface_info.methods.contains("area"));

    try testing.expect(prog.consts.contains("MAX"));
    try testing.expectEqual(@as(usize, 1), prog.tests.items.len);
    try testing.expect(prog.error_names.contains("divide_by_zero"));
    try testing.expectEqual(@as(u32, 1), prog.error_names.get("divide_by_zero").?);
    try testing.expect(prog.expr_types.count() > 0);
    try testing.expectEqual(@as(usize, 0), prog.instantiations.items.len);
}

test "E0201 undefined symbol" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{try exprStmt(a, try ident(a, "nope"))}, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0201", 1);
}

test "E0201 unknown type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{try letStmt(a, "x", try named(a, "Mystery"), try intLit(a, 1), false)}, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0201", 1);
}

test "E0202 string where i32 expected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{try letStmt(a, "x", try i32T(a), try strLit(a, "hi"), false)}, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0202 numeric types do not convert implicitly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{try letStmt(a, "s", null, try binaryExpr(a, .add, try ident(a, "a"), try ident(a, "b")), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "f", &.{ paramDecl("a", try i32T(a)), paramDecl("b", try named(a, "i64")) }, null, body) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0202 missing return value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "f", &.{}, try i32T(a), try mkBlock(a, &.{}, null)) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0203 unknown field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try structDeclEx(a, .struct_, "P", &.{fieldDecl(a, "x", try i32T(a))}, &.{});
    const body = try mkBlock(a, &.{
        try letStmt(a, "p", null, try structInitExpr(a, "P", &.{try fieldInit(a, "x", try intLit(a, 1))}), false),
        try letStmt(a, "y", null, try fieldExpr(a, try ident(a, "p"), "y"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = p },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0203", 1);
}

test "E0203 missing struct field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try structDeclEx(a, .struct_, "P", &.{ fieldDecl(a, "x", try i32T(a)), fieldDecl(a, "y", try i32T(a)) }, &.{});
    const body = try mkBlock(a, &.{try letStmt(a, "p", null, try structInitExpr(a, "P", &.{try fieldInit(a, "x", try intLit(a, 1))}), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = p },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0203", 1);
}

test "E0203 duplicate struct initializer field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try structDeclEx(a, .struct_, "P", &.{fieldDecl(a, "x", try i32T(a))}, &.{});
    const body = try mkBlock(a, &.{try letStmt(a, "p", null, try structInitExpr(a, "P", &.{
        try fieldInit(a, "x", try intLit(a, 1)),
        try fieldInit(a, "x", try intLit(a, 2)),
    }), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = p },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0203", 1);
}

test "E0301 assign to immutable let" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try intLit(a, 1), false),
        try assignStmt(a, try ident(a, "x"), try intLit(a, 2)),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0301", 1);
}

test "E0301 assign to immutable parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "f", &.{paramDecl("a", try i32T(a))}, null, try mkBlock(a, &.{
        try assignStmt(a, try ident(a, "a"), try intLit(a, 1)),
    }, null)) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0301", 1);
    try expectDiagContains(&diags, "E0301", "mut");
}

test "E0302 use after move" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .class, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const body = try mkBlock(a, &.{
        try letStmt(a, "b", null, try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}), true),
        try letStmt(a, "c", null, try ident(a, "b"), false),
        try letStmt(a, "d", null, try ident(a, "b"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0302", 1);
    try expectDiagContains(&diags, "E0302", "b");
}

test "E0302 use after move into function argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .class, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const take = try fnDecl(a, "take", &.{paramDecl("b", try named(a, "B"))}, null, try mkBlock(a, &.{}, null));
    const body = try mkBlock(a, &.{
        try letStmt(a, "b", null, try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}), true),
        try exprStmt(a, try callExpr(a, try ident(a, "take"), &.{try ident(a, "b")})),
        try letStmt(a, "n", null, try fieldExpr(a, try ident(a, "b"), "len"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = take },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0302", 1);
}

test "E0303 &mut of immutable let" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try intLit(a, 1), false),
        try letStmt(a, "p", null, try unaryExpr(a, .addr_of_mut, try ident(a, "x")), false),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0303", 1);
}

test "E0303 assign while mutably borrowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try intLit(a, 1), true),
        try letStmt(a, "p", null, try unaryExpr(a, .addr_of_mut, try ident(a, "x")), false),
        try assignStmt(a, try ident(a, "x"), try intLit(a, 2)),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0303", 1);
}

test "E0303 two &mut of the same value in one call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{ paramDecl("a", try refOf(a, try i32T(a), true)), paramDecl("b", try refOf(a, try i32T(a), true)) }, null, try mkBlock(a, &.{}, null));
    const body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try intLit(a, 1), true),
        try exprStmt(a, try callExpr(a, try ident(a, "f"), &.{
            try unaryExpr(a, .addr_of_mut, try ident(a, "x")),
            try unaryExpr(a, .addr_of_mut, try ident(a, "x")),
        })),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = f },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0303", 1);
}

test "E0303 move while mutably borrowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .class, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const body = try mkBlock(a, &.{
        try letStmt(a, "b", null, try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}), true),
        try letStmt(a, "p", null, try unaryExpr(a, .addr_of_mut, try ident(a, "b")), false),
        try letStmt(a, "c", null, try ident(a, "b"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0303", 1);
}

test "E0401 optional used where non-optional expected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "m", try optOf(a, try i32T(a)), try intLit(a, 1), false),
        try letStmt(a, "y", try i32T(a), try ident(a, "m"), false),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0401", 1);
    try expectDiagContains(&diags, "E0401", "?i32");
}

test "E0401 optional passed to non-optional parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try fnDecl(a, "g", &.{paramDecl("a", try i32T(a))}, null, try mkBlock(a, &.{}, null));
    const body = try mkBlock(a, &.{
        try letStmt(a, "m", try optOf(a, try i32T(a)), try intLit(a, 1), false),
        try exprStmt(a, try callExpr(a, try ident(a, "g"), &.{try ident(a, "m")})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = g },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0401", 1);
}

test "E0402 if capture on non-optional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{try exprStmt(a, try ifExpr(a, &.{ifBranch(try intLit(a, 1), "v", try mkBlock(a, &.{}, null))}, null))}, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0402", 1);
}

test "E0402 unwrap on non-optional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try intLit(a, 1), false),
        try exprStmt(a, try unwrapExpr(a, try ident(a, "x"))),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0402", 1);
}

test "E0402 orelse on non-optional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try intLit(a, 1), false),
        try exprStmt(a, try orelseExpr(a, try ident(a, "x"), try intLit(a, 2))),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0402", 1);
}

test "E0601 unhandled fallible call in statement position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{}, try errOf(a, try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 0))}, null));
    const body = try mkBlock(a, &.{try exprStmt(a, try callExpr(a, try ident(a, "f"), &.{}))}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = f },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0601", 1);
    try expectDiagContains(&diags, "E0601", "try");
}

test "E0601 try in non-fallible function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{}, try errOf(a, try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 0))}, null));
    const g = try fnDecl(a, "g", &.{}, try i32T(a), try mkBlock(a, &.{try returnStmt(a, try tryExpr(a, try callExpr(a, try ident(a, "f"), &.{})))}, null));
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = f }, .{ .fn_decl = g } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0601", 1);
}

test "E0601 return error from non-fallible function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.oops"))}, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "f", &.{}, try i32T(a), body) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0601", 1);
}

test "E0602 catch inside block-level try" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{}, try errOf(a, try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 0))}, null));
    const inner = try mkBlock(a, &.{
        try exprStmt(a, try catchExpr(a, try callExpr(a, try ident(a, "f"), &.{}), "e", try blockExpr(a, try mkBlock(a, &.{try returnStmt(a, null)}, null)))),
    }, null);
    const body = try mkBlock(a, &.{try exprStmt(a, try tryBlockExpr(a, inner, null))}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = f },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0602", 1);
}

test "E0603 empty catch handler" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try fnDecl(a, "g", &.{}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{}, null));
    const body = try mkBlock(a, &.{
        try exprStmt(a, try catchExpr(a, try callExpr(a, try ident(a, "g"), &.{}), null, try blockExpr(a, try mkBlock(a, &.{}, null)))),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = g },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0603", 1);
}

test "E0500 generic function used as a value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{try returnStmt(a, try ident(a, "x"))}, null));
    const body = try mkBlock(a, &.{try letStmt(a, "f", null, try ident(a, "id"), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = id_fn },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 1);
}

test "positive: generic function instantiation is recorded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{try returnStmt(a, try ident(a, "x"))}, null));
    const body = try mkBlock(a, &.{try letStmt(a, "v", null, try callExpr(a, try ident(a, "id"), &.{try intLit(a, 7)}), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = id_fn },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(usize, 1), prog.instantiations.items.len);
    try testing.expectEqualStrings("id$i32", prog.instantiations.items[0].mangled);
    try testing.expect(prog.fn_sigs.contains("id$i32"));
}

test "E0501 generic constraint not satisfied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .struct_, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const mx = try genericFnDecl(a, "mx", &.{genericParam("T", &.{"Ordered"})}, &.{ paramDecl("a", try named(a, "T")), paramDecl("b", try named(a, "T")) }, try named(a, "T"), try mkBlock(a, &.{try returnStmt(a, try ident(a, "a"))}, null));
    const body = try mkBlock(a, &.{
        try letStmt(a, "v", null, try callExpr(a, try ident(a, "mx"), &.{
            try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}),
            try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 2))}),
        }), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = mx },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
    try expectDiagContains(&diags, "E0501", "Ordered");
}

test "E0502 cannot infer generic parameter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const make_fn = try genericFnDecl(a, "make", &.{genericParam("T", &.{})}, &.{}, try optOf(a, try named(a, "T")), try mkBlock(a, &.{try returnStmt(a, try nullLit(a))}, null));
    const body = try mkBlock(a, &.{try letStmt(a, "v", null, try callExpr(a, try ident(a, "make"), &.{}), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = make_fn },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0502", 1);
}

test "E0701 raw pointer dereference outside unsafe; allowed inside unsafe block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p_ty = try rawPtrOf(a, try i32T(a), true);

    const bad_body = try mkBlock(a, &.{try returnStmt(a, try unaryExpr(a, .deref, try ident(a, "p")))}, null);
    const bad_fn = try fnDecl(a, "bad", &.{paramDecl("p", p_ty)}, try i32T(a), bad_body);
    var bad_file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = bad_fn }});
    const bad_diags = try runChecked(&arena, &bad_file);
    try expectCodeCount(&bad_diags, "E0701", 1);

    const good_body = try mkBlock(a, &.{try returnStmt(a, try unsafeBlockExpr(a, try mkBlock(a, &.{try returnStmt(a, try unaryExpr(a, .deref, try ident(a, "p")))}, null)))}, null);
    const good_fn = try fnDecl(a, "good", &.{paramDecl("p", p_ty)}, try i32T(a), good_body);
    var good_file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = good_fn }});
    const good_diags = try runChecked(&arena, &good_file);
    try expectClean(&good_diags);
}

test "E0701 allowed in #![unsafe] modules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p_ty = try rawPtrOf(a, try i32T(a), true);
    const body = try mkBlock(a, &.{try returnStmt(a, try unaryExpr(a, .deref, try ident(a, "p")))}, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "f", &.{paramDecl("p", p_ty)}, try i32T(a), body) }});
    file.is_unsafe = true;
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0605 explicit error sets in block-level try are unsupported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inner = try mkBlock(a, &.{}, null);
    const body = try mkBlock(a, &.{try exprStmt(a, try tryBlockExpr(a, inner, "ErrSet"))}, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0605", 1);
}

test "E0703 defer inside a loop body is rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loop_body = try mkBlock(a, &.{
        try deferStmt(a, try exprStmt(a, try builtinExpr(a, "@println", &.{try strLit(a, "x")}))),
    }, null);
    const body = try mkBlock(a, &.{
        try whileStmt(a, try boolLit(a, false), loop_body),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0703", 1);
}

test "E0205 private symbol accessed through import alias" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const print_fn = try fnDecl(a, "print", &.{}, null, try mkBlock(a, &.{}, null));
    const body = try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try fieldExpr(a, try ident(a, "io"), "print"), &.{})),
    }, null);
    var file = try mkFile(a, "main", &.{importDecl("std.io", null)}, &.{
        .{ .fn_decl = print_fn },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0205", 1);
}

test "E0202 non-exhaustive enum match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const op = try enumDecl(a, "Op", &.{ enumVariant(a, "add", null), enumVariant(a, "sub", null) });
    const body = try mkBlock(a, &.{
        try exprStmt(a, try matchExpr(a, try ident(a, "o"), &.{variantArm("add", null, try mkBlock(a, &.{}, null))})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .enum_decl = op },
        .{ .fn_decl = try fnDecl(a, "main", &.{paramDecl("o", try named(a, "Op"))}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "missing variant '.sub'");
}

test "positive: exhaustive match with diverging arms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const op = try enumDecl(a, "Op", &.{ enumVariant(a, "add", null), enumVariant(a, "sub", null) });
    const body = try mkBlock(a, &.{
        try returnStmt(a, try matchExpr(a, try ident(a, "o"), &.{
            variantArm("add", null, try mkBlock(a, &.{try returnStmt(a, try intLit(a, 1))}, null)),
            variantArm("sub", null, try mkBlock(a, &.{try returnStmt(a, try intLit(a, 2))}, null)),
        })),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .enum_decl = op },
        .{ .fn_decl = try fnDecl(a, "f", &.{paramDecl("o", try named(a, "Op"))}, try i32T(a), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: array literals infer length and element type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const arr_e = try arrayLitExpr(a, try arrayOf(a, 3, try i32T(a)), &.{ try intLit(a, 1), try intLit(a, 2), try intLit(a, 3) });
    const inferred_e = try arrayLitExpr(a, try inferredArrayOf(a, try i32T(a)), &.{ try intLit(a, 4), try intLit(a, 5), try intLit(a, 6) });
    const body = try mkBlock(a, &.{
        try letStmt(a, "a", null, arr_e, false),
        try letStmt(a, "b", null, inferred_e, false),
        try letStmt(a, "x", null, try indexExpr(a, try ident(a, "a"), try intLit(a, 1)), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) }});
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    const a_ty = prog.typeOf(arr_e);
    const b_ty = prog.typeOf(inferred_e);
    try testing.expectEqual(@as(u64, 3), ctx.get(a_ty).array.len);
    try testing.expectEqual(@as(u64, 3), ctx.get(b_ty).array.len);
    try testing.expectEqualStrings("[3]i32", ctx.describe(a_ty));
}

test "E0202 array literal length mismatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try letStmt(a, "a", null, try arrayLitExpr(a, try arrayOf(a, 2, try i32T(a)), &.{ try intLit(a, 1), try intLit(a, 2), try intLit(a, 3) }), false),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0202 builtin argument type mismatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try exprStmt(a, try builtinExpr(a, "@print", &.{try intLit(a, 1)})),
        try letStmt(a, "n", null, try builtinExpr(a, "@len", &.{try strLit(a, "abc")}), false),
    }, null);
    const diags = try checkMain(&arena, body);
    try expectCodeCount(&diags, "E0202", 1);
}

test "positive: loops, if capture and optional handling" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sum_body = try mkBlock(a, &.{
        try letStmt(a, "total", try i32T(a), try intLit(a, 0), true),
        try forStmt(a, "it", try ident(a, "items"), try mkBlock(a, &.{
            try assignStmt(a, try ident(a, "total"), try binaryExpr(a, .add, try ident(a, "total"), try ident(a, "it"))),
        }, null)),
        try whileStmt(a, try binaryExpr(a, .gt, try ident(a, "total"), try intLit(a, 10)), try mkBlock(a, &.{
            try assignStmt(a, try ident(a, "total"), try binaryExpr(a, .sub, try ident(a, "total"), try intLit(a, 1))),
            try exprStmt(a, try ifExpr(a, &.{ifBranch(try binaryExpr(a, .eq, try ident(a, "total"), try intLit(a, 19)), null, try mkBlock(a, &.{try breakStmt(a)}, null))}, null)),
            try continueStmt(a),
        }, null)),
        try returnStmt(a, try ident(a, "total")),
    }, null);
    const sum_fn = try fnDecl(a, "sum", &.{paramDecl("items", try sliceOf(a, try i32T(a)))}, try i32T(a), sum_body);

    const maybe_body = try mkBlock(a, &.{
        try exprStmt(a, try ifExpr(a, &.{ifBranch(try ident(a, "maybe"), "v", try mkBlock(a, &.{
            try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "v"), try named(a, "i64"))})),
        }, null))}, try mkBlock(a, &.{}, null))),
    }, null);
    const maybe_fn = try fnDecl(a, "show", &.{paramDecl("maybe", try optOf(a, try i32T(a)))}, null, maybe_body);

    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = sum_fn }, .{ .fn_decl = maybe_fn } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: error unions via try, catch and block-level try" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{}, try errOf(a, try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 1))}, null));
    const g_body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try tryExpr(a, try callExpr(a, try ident(a, "f"), &.{})), false),
        try exprStmt(a, try tryBlockExpr(a, try mkBlock(a, &.{
            try exprStmt(a, try callExpr(a, try ident(a, "f"), &.{})),
            try exprStmt(a, try builtinExpr(a, "@print", &.{try strLit(a, "ok")})),
        }, null), null)),
        try returnStmt(a, try ident(a, "x")),
    }, null);
    const g = try fnDecl(a, "g", &.{}, try errOf(a, try i32T(a)), g_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = f }, .{ .fn_decl = g } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: struct method call and interface impl static dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pt = try structDeclEx(a, .struct_, "Pt", &.{fieldDecl(a, "x", try named(a, "f64"))}, &.{});
    const area_iface = try fnDeclEx(a, "area", &.{selfParam(try refOf(a, try named(a, "Self"), false))}, try named(a, "f64"), null, .private, &.{}, &.{});
    const iface = try interfaceDecl(a, "Shape", &.{area_iface});
    const area_impl = try fnDecl(a, "area", &.{selfParam(try refOf(a, try named(a, "Pt"), false))}, try named(a, "f64"), try mkBlock(a, &.{try returnStmt(a, try fieldExpr(a, try selfRef(a), "x"))}, null));
    const impl = try implDecl(a, "Shape", "Pt", &.{area_impl});
    const body = try mkBlock(a, &.{
        try letStmt(a, "p", null, try structInitExpr(a, "Pt", &.{try fieldInit(a, "x", try floatLit(a, "1.5"))}), false),
        try letStmt(a, "v", null, try callExpr(a, try fieldExpr(a, try ident(a, "p"), "area"), &.{}), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = pt },
        .{ .interface_decl = iface },
        .{ .impl_decl = impl },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

// Parser -> checker integration tests. The embedded Z sources use RFC-0001
// (M1.1) syntax: every non-block-like statement ends with `;`, module/import/
// const/no-body-fn declarations end with `;`, block-like statements do not,
// and tail expressions keep no trailing `;`.

test "integration: parse + check an acceptance-style program" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Counter {
        \\    value: i32
        \\
        \\    fn add(self: &mut Counter, n: i32) -> void {
        \\        self.value = self.value + n;
        \\    }
        \\}
        \\
        \\enum Op { add, sub }
        \\
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
        \\
        \\fn safe_div(a: i32, b: i32) -> !i32 {
        \\    if (b == 0) {
        \\        return error.divide_by_zero;
        \\    }
        \\    return a / b;
        \\}
        \\
        \\fn find() -> ?usize {
        \\    return null;
        \\}
        \\
        \\fn main() -> !void {
        \\    var c = Counter { value: 0 };
        \\    c.add(1);
        \\    c.add(2);
        \\    let r = safe_div(10, 2) catch |e| {
        \\        return;
        \\    };
        \\    @print_i(r as i64);
        \\    let y = id(7);
        \\    @print_i(y as i64);
        \\    let maybe = find();
        \\    if (maybe) |idx| {
        \\        @print_u(idx as u64);
        \\    } else {
        \\        @println("none");
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = parser.parseFile(a, source, &parse_diags) catch |e| {
        for (parse_diags.items.items) |d| std.debug.print("parse diagnostic [{s}] {s}\n", .{ d.code, d.message });
        return e;
    };
    try expectClean(&parse_diags);

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectClean(&check_diags);
    try testing.expect(prog.main_fn != null);
    try testing.expect(prog.aggregates.contains("Counter"));
    try testing.expect(prog.aggregates.get("Counter").?.methods.contains("add"));
    try testing.expect(prog.enums.contains("Op"));
    try testing.expect(prog.error_names.contains("divide_by_zero"));
    try testing.expectEqual(@as(usize, 1), prog.instantiations.items.len);
    try testing.expectEqualStrings("id$i32", prog.instantiations.items[0].mangled);
}

test "integration: block-level try auto-propagates fallible bindings" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn safe_div(a: i32, b: i32) -> !i32 {
        \\    if (b == 0) {
        \\        return error.divide_by_zero;
        \\    }
        \\    return a / b;
        \\}
        \\
        \\fn report_block(a: i32, b: i32) -> !void {
        \\    try {
        \\        let x = safe_div(a, b);
        \\        let y = safe_div(x, 2);
        \\        @print_i(y as i64);
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectClean(&check_diags);
}

test "integration: merged module items resolve through import aliases" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Simulates the pipeline merging imported std modules into one ast.File:
    // the `io.*` symbols live in the same file but are declared `pub`.
    const source =
        \\module main;
        \\
        \\import std.io;
        \\
        \\pub fn print_int(n: i64) -> void {
        \\    @print_i(n);
        \\}
        \\
        \\pub fn newline() -> void {
        \\    @println("");
        \\}
        \\
        \\fn main() -> !void {
        \\    io.print_int(42);
        \\    io.newline();
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectClean(&check_diags);
}

test "E0601 fallible let binding outside a try block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{}, try errOf(a, try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 0))}, null));
    const body = try mkBlock(a, &.{try letStmt(a, "x", null, try callExpr(a, try ident(a, "f"), &.{}), false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = f },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0601", 1);
}

test "integration: parser + checker reports E0301" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let x = 1;
        \\    x = 2;
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectCodeCount(&check_diags, "E0301", 1);
}

// RFC-0001 (M1.1): statements must end with `;`. The frontend is currently in
// its permissive phase (newline termination still accepted), so this test
// skips itself; when the strict phase lands it becomes the E0104 gate.
test "integration: missing ';' is reported as E0104 (RFC-0001)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let x = 1
        \\    x = 2;
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    const parse_result = parser.parseFile(a, source, &parse_diags);
    if (countCode(&parse_diags, "E0104") > 0) {
        // Strict parser phase: the missing `;` was diagnosed.
        return;
    }
    if (parse_result) |_| {
        // Permissive parser phase: newline still terminates statements.
        return error.SkipZigTest;
    } else |_| {
        for (parse_diags.items.items) |d| std.debug.print("parse diagnostic [{s}] {s}\n", .{ d.code, d.message });
        return error.TestExpectedEqual;
    }
}

test "integration: #![unsafe] gates raw pointer access (E0701 otherwise)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const safe_src =
        \\module main;
        \\
        \\fn load(p: *mut i32) -> i32 {
        \\    return *p;
        \\}
    ;
    var d1 = diag.DiagBag.init(a);
    var f1 = try parser.parseFile(a, safe_src, &d1);
    var ctx1 = try types.TypeCtx.init(a);
    var c1 = diag.DiagBag.init(a);
    var p1 = try check(a, &ctx1, &f1, &c1);
    try expectCodeCount(&c1, "E0701", 1);

    const unsafe_src =
        \\#![unsafe]
        \\module main;
        \\
        \\fn load(p: *mut i32) -> i32 {
        \\    return *p;
        \\}
    ;
    var d2 = diag.DiagBag.init(a);
    var f2 = try parser.parseFile(a, unsafe_src, &d2);
    try expectClean(&d2);
    var ctx2 = try types.TypeCtx.init(a);
    var c2 = diag.DiagBag.init(a);
    var p2 = try check(a, &ctx2, &f2, &c2);
    try expectClean(&c2);
    _ = &p1;
    _ = &p2;
}

// ===========================================================================
// RFC-0002 concrete error sets
// ===========================================================================

test "integration: concrete error set + exhaustive match (parser -> checker)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error FileError {
        \\    not_found
        \\    permission_denied
        \\}
        \\
        \\fn read() -> FileError!i32 {
        \\    return error.not_found;
        \\}
        \\
        \\fn report() -> !void {
        \\    let x = read() catch |err| {
        \\        match err {
        \\            .not_found => { return; }
        \\            .permission_denied => { return; }
        \\        }
        \\    };
        \\    @print_i(x as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = parser.parseFile(a, source, &parse_diags) catch |e| {
        for (parse_diags.items.items) |d| std.debug.print("parse diagnostic [{s}] {s}\n", .{ d.code, d.message });
        return e;
    };
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectClean(&check_diags);
    const info = prog.error_sets.get("FileError").?;
    try testing.expectEqual(@as(usize, 2), info.variants.len);
    try testing.expectEqualStrings("FileError", prog.fn_error_sets.get("read").?);
    // `report` returns inferred `!void`, so its recorded set is the empty marker.
    try testing.expectEqualStrings("", prog.fn_error_sets.get("report").?);
    try testing.expectEqual(info.codeOf("not_found").?, prog.error_names.get("not_found").?);
}

test "integration: E0606 return error outside concrete set (parser -> checker)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E { a }
        \\error F { b }
        \\
        \\fn f() -> E!i32 {
        \\    return error.b;
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectCodeCount(&check_diags, "E0606", 1);
    try expectDiagContains(&check_diags, "E0606", "b");
}

test "integration: E0608 non-exhaustive error match (parser -> checker)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    a
        \\    b
        \\}
        \\
        \\fn f() -> E!void {
        \\    return error.a;
        \\}
        \\
        \\fn g() -> !void {
        \\    f() catch |err| {
        \\        match err {
        \\            .a => { return; }
        \\        }
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectCodeCount(&check_diags, "E0608", 1);
    try expectDiagContains(&check_diags, "E0608", "b");
}

test "integration: same error variant may be declared in different error sets (parser -> checker)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E { dup }
        \\error F { dup }
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var check_diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &check_diags);
    defer prog.deinit();
    try expectClean(&check_diags);
    const e = prog.error_sets.get("E").?;
    const f = prog.error_sets.get("F").?;
    try testing.expectEqual(@as(u32, 1), e.variants[0].code);
    try testing.expectEqual(e.variants[0].code, f.variants[0].code); // shared code
}



test "positive: concrete error sets are collected and fn sets recorded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const set_e = try errorSetDecl(a, "E", &.{ errVariant("a"), errVariant("b") });

    const f_body = try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.a"))}, null);
    const f = try fnDecl(a, "f", &.{}, try errSetUnionOf(a, "E", try i32T(a)), f_body);

    const g_body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try tryExpr(a, try callExpr(a, try ident(a, "f"), &.{})), false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "x"), try named(a, "i64"))})),
        try returnStmt(a, null),
    }, null);
    const g = try fnDecl(a, "g", &.{}, try errSetUnionOf(a, "E", try named(a, "void")), g_body);

    const plain_body = try mkBlock(a, &.{try returnStmt(a, try intLit(a, 7))}, null);
    const plain = try fnDecl(a, "plain", &.{}, try errOf(a, try i32T(a)), plain_body);

    var file = try errSetFile(a, &.{set_e}, &.{ f, g, plain });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    const info = prog.error_sets.get("E").?;
    try testing.expectEqual(@as(usize, 2), info.variants.len);
    try testing.expect(info.contains("a"));
    try testing.expect(info.contains("b"));
    try testing.expectEqual(info.codeOf("a").?, prog.error_names.get("a").?);
    try testing.expectEqualStrings("E", prog.fn_error_sets.get("f").?);
    try testing.expectEqualStrings("E", prog.fn_error_sets.get("g").?);
    try testing.expectEqualStrings("", prog.fn_error_sets.get("plain").?);
    try testing.expect(!prog.fn_error_sets.contains("main"));
    try testing.expectEqualStrings("!i32", ctx.describe(prog.fn_sigs.get("f").?.ret));
    try testing.expectEqualStrings("!void", ctx.describe(prog.fn_sigs.get("g").?.ret));

    // expr_types: `try f()` has the payload type, the error literal has the
    // function's error-union type (payload unchanged by the concrete set).
    const try_expr = g_body.stmts[0].let_decl.init.?;
    try testing.expectEqualStrings("i32", ctx.describe(prog.typeOf(try_expr)));
    const f_ret_val = f_body.stmts[0].return_stmt.value.?;
    try testing.expectEqualStrings("!i32", ctx.describe(prog.typeOf(f_ret_val)));
}

test "E0606 return error not in declared set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set_e = try errorSetDecl(a, "E", &.{errVariant("a")});
    const set_f = try errorSetDecl(a, "F", &.{errVariant("b")});
    const f = try fnDecl(a, "f", &.{}, try errSetUnionOf(a, "E", try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.b"))}, null));
    var file = try errSetFile(a, &.{ set_e, set_f }, &.{f});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "'b'");
    try expectDiagContains(&diags, "E0606", "'E'");
}

test "E0606 try propagates a non-subset error set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Error-set subtyping is checked by variant *name* (M2 simplification:
    // synonymous variants share one global error code); distinct sets may share
    // names. "try" into the same set is allowed.
    const src_set = try errorSetDecl(a, "SrcSet", &.{errVariant("s_err")});
    const narrow_set = try errorSetDecl(a, "NarrowSet", &.{errVariant("n_err")});

    const src = try fnDecl(a, "src", &.{}, try errSetUnionOf(a, "SrcSet", try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.s_err"))}, null));
    const dst_bad = try fnDecl(a, "dst_bad", &.{}, try errSetUnionOf(a, "NarrowSet", try named(a, "void")), try mkBlock(a, &.{
        try exprStmt(a, try tryExpr(a, try callExpr(a, try ident(a, "src"), &.{}))),
    }, null));
    // Same-set propagation chain: allowed (src errors == dst errors).
    const dst_ok = try fnDecl(a, "dst_ok", &.{}, try errSetUnionOf(a, "SrcSet", try named(a, "void")), try mkBlock(a, &.{
        try exprStmt(a, try tryExpr(a, try callExpr(a, try ident(a, "src"), &.{}))),
    }, null));

    var file = try errSetFile(a, &.{ src_set, narrow_set }, &.{ src, dst_bad, dst_ok });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "s_err");
}

test "E0606 catch handler propagating err into a smaller set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src_set = try errorSetDecl(a, "SrcSet", &.{errVariant("s_err")});
    const narrow_set = try errorSetDecl(a, "NarrowSet", &.{errVariant("n_err")});
    const src = try fnDecl(a, "src", &.{}, try errSetUnionOf(a, "SrcSet", try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.s_err"))}, null));
    const handler = try blockExpr(a, try mkBlock(a, &.{try returnStmt(a, try ident(a, "e"))}, null));
    const g_body = try mkBlock(a, &.{
        try letStmt(a, "q", null, try catchExpr(a, try callExpr(a, try ident(a, "src"), &.{}), "e", handler), false),
    }, null);
    const g = try fnDecl(a, "g", &.{}, try errSetUnionOf(a, "NarrowSet", try named(a, "void")), g_body);
    var file = try errSetFile(a, &.{ src_set, narrow_set }, &.{ src, g });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "s_err");
}

test "E0607 duplicate error set name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try errorSetDecl(a, "Dup", &.{errVariant("a")});
    const two = try errorSetDecl(a, "Dup", &.{errVariant("b")});
    var file = try errSetFile(a, &.{ one, two }, &.{});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
}

test "E0607 error set name clashes with function name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "Clash", &.{errVariant("a")});
    const fn_decl_ = try fnDecl(a, "Clash", &.{}, null, try mkBlock(a, &.{}, null));
    var file = try errSetFile(a, &.{set}, &.{fn_decl_});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
}

test "E0607 duplicate variant inside one set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "E", &.{ errVariant("a"), errVariant("a") });
    var file = try errSetFile(a, &.{set}, &.{});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
}

test "positive: same variant in different error sets is allowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try errorSetDecl(a, "E", &.{errVariant("invalid"), errVariant("closed")});
    const f = try errorSetDecl(a, "F", &.{errVariant("invalid"), errVariant("timeout")});
    const ret_e = try fnDecl(a, "ret_e", &.{}, try errSetUnionOf(a, "E", try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.invalid"))}, null));
    const ret_f = try fnDecl(a, "ret_f", &.{}, try errSetUnionOf(a, "F", try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.invalid"))}, null));
    var file = try errSetFile(a, &.{ e, f }, &.{ ret_e, ret_f });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0607 match error.NAME ambiguous across error sets (existing rule)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try errorSetDecl(a, "E", &.{errVariant("invalid")});
    const f = try errorSetDecl(a, "F", &.{errVariant("invalid")});
    const m = try matchExpr(a, try ident(a, "error.invalid"), &.{ variantArm("invalid", null, try mkBlock(a, &.{try returnStmt(a, null)}, null)) });
    const main_body = try mkBlock(a, &.{ try exprStmt(a, m) }, null);
    var file = try errSetFile(a, &.{ e, f }, &.{try fnDecl(a, "main", &.{}, try errSetUnionOf(a, "E", try named(a, "void")), main_body)});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
}

test "E0607 unknown error set in return type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try fnDecl(a, "f", &.{}, try errSetUnionOf(a, "Nope", try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 1))}, null));
    var file = try errSetFile(a, &.{}, &.{f});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
    try expectDiagContains(&diags, "E0607", "Nope");
}

test "E0607 error set name reused as value type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "E", &.{errVariant("a")});
    const f_body = try mkBlock(a, &.{try letStmt(a, "x", try named(a, "E"), try intLit(a, 1), false)}, null);
    const f = try fnDecl(a, "f", &.{}, null, f_body);
    var file = try errSetFile(a, &.{set}, &.{f});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
}

test "E0608 concrete-set match missing variant" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "E", &.{ errVariant("a"), errVariant("b") });
    const f = try fnDecl(a, "f", &.{}, try errSetUnionOf(a, "E", try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.a"))}, null));
    const match_arm = variantArm("a", null, try mkBlock(a, &.{try returnStmt(a, null)}, null));
    const handler = try blockExpr(a, try mkBlock(a, &.{
        try exprStmt(a, try matchExpr(a, try ident(a, "e"), &.{match_arm})),
    }, null));
    const g_body = try mkBlock(a, &.{
        try exprStmt(a, try catchExpr(a, try callExpr(a, try ident(a, "f"), &.{}), "e", handler)),
    }, null);
    const g = try fnDecl(a, "g", &.{}, try errOf(a, try named(a, "void")), g_body);
    var file = try errSetFile(a, &.{set}, &.{ f, g });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0608", 1);
    try expectDiagContains(&diags, "E0608", "b");
    try expectDiagContains(&diags, "E0608", "E");
}

test "positive: exhaustive concrete-set match with else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "E", &.{errVariant("a")});
    const f = try fnDecl(a, "f", &.{}, try errSetUnionOf(a, "E", try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.a"))}, null));
    const handler = try blockExpr(a, try mkBlock(a, &.{
        try exprStmt(a, try matchExpr(a, try ident(a, "e"), &.{
            variantArm("a", null, try mkBlock(a, &.{try returnStmt(a, null)}, null)),
            wildcardArm(try mkBlock(a, &.{try returnStmt(a, null)}, null)),
        })),
    }, null));
    const g_body = try mkBlock(a, &.{
        try exprStmt(a, try catchExpr(a, try callExpr(a, try ident(a, "f"), &.{}), "e", handler)),
    }, null);
    const g = try fnDecl(a, "g", &.{}, try errOf(a, try named(a, "void")), g_body);
    var file = try errSetFile(a, &.{set}, &.{ f, g });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0608 inferred (any) error match requires else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const any_f = try fnDecl(a, "anyf", &.{}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.whatever"))}, null));
    const match_arm = variantArm("whatever", null, try mkBlock(a, &.{try returnStmt(a, null)}, null));
    const handler = try blockExpr(a, try mkBlock(a, &.{
        try exprStmt(a, try matchExpr(a, try ident(a, "e"), &.{match_arm})),
    }, null));
    const g_body = try mkBlock(a, &.{
        try exprStmt(a, try catchExpr(a, try callExpr(a, try ident(a, "anyf"), &.{}), "e", handler)),
    }, null);
    const g = try fnDecl(a, "g", &.{}, try errOf(a, try named(a, "void")), g_body);
    var file = try errSetFile(a, &.{}, &.{ any_f, g });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0608", 1);
}

test "E0607 match error.NAME not in any set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try mkBlock(a, &.{
        try exprStmt(a, try matchExpr(a, try ident(a, "error.zzz"), &.{
            variantArm("zzz", null, try mkBlock(a, &.{try returnStmt(a, null)}, null)),
        })),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "g", &.{}, null, body) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0607", 1);
}

test "positive: Set!T payload types are preserved (Set!?i32, Set!void)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "E", &.{errVariant("a")});
    const f = try fnDecl(a, "f", &.{}, try errSetUnionOf(a, "E", try optOf(a, try i32T(a))), try mkBlock(a, &.{try returnStmt(a, try nullLit(a))}, null));
    const h = try fnDecl(a, "h", &.{}, try errSetUnionOf(a, "E", try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, null)}, null));
    var file = try errSetFile(a, &.{set}, &.{ f, h });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqualStrings("!?i32", ctx.describe(prog.fn_sigs.get("f").?.ret));
    try testing.expectEqualStrings("!void", ctx.describe(prog.fn_sigs.get("h").?.ret));
    try testing.expectEqualStrings("E", prog.fn_error_sets.get("h").?);
}

test "positive: inferred !T semantics unchanged when error sets exist" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try errorSetDecl(a, "E", &.{errVariant("a")});
    const legacy = try fnDecl(a, "legacy", &.{}, try errOf(a, try i32T(a)), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.legacy_err"))}, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, try builtinExpr(a, "@println", &.{try strLit(a, "ok")}))}, null);
    const main_fn = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body);
    var file = try errSetFile(a, &.{set}, &.{ legacy, main_fn });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: error names are interned deterministically" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f1 = try fnDecl(a, "f1", &.{}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.alpha"))}, null));
    const f2 = try fnDecl(a, "f2", &.{}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, try ident(a, "error.beta"))}, null));
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = f1 }, .{ .fn_decl = f2 } });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(u32, 1), prog.error_names.get("alpha").?);
    try testing.expectEqual(@as(u32, 2), prog.error_names.get("beta").?);
}


// ===========================================================================
// RFC-0004 multi-instantiation monomorphization
// ===========================================================================

test "positive: one generic fn instantiates for 4 concrete types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));

    const c1 = try callExpr(a, try ident(a, "id"), &.{try intLit(a, 1)});
    const c2 = try callExpr(a, try ident(a, "id"), &.{try castExpr(a, try intLit(a, 1), try named(a, "i64"))});
    const c3 = try callExpr(a, try ident(a, "id"), &.{try floatLit(a, "1.5")});
    const c4 = try callExpr(a, try ident(a, "id"), &.{try strLit(a, "hi")});

    const main_body = try mkBlock(a, &.{
        try letStmt(a, "v1", null, c1, false),
        try letStmt(a, "v2", null, c2, false),
        try letStmt(a, "v3", null, c3, false),
        try letStmt(a, "v4", null, c4, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "v1"), try named(a, "i64"))})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try ident(a, "v2")})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "v3"), try named(a, "i64"))})),
        try exprStmt(a, try builtinExpr(a, "@println", &.{try ident(a, "v4")})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, null, main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = id_fn }, .{ .fn_decl = main_fn } });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    try testing.expectEqual(@as(usize, 4), prog.instantiations.items.len);
    const expected_names = [_][]const u8{ "i32", "i64", "f64", "str" };
    const expected_mangled = [_][]const u8{ "id$i32", "id$i64", "id$f64", "id$str" };
    const calls = [_]*ast.Expr{ c1, c2, c3, c4 };
    for (expected_names, expected_mangled, calls, 0..) |name, mangled, call_expr, i| {
        try testing.expectEqualStrings(name, prog.instantiations.items[i].type_names[0]);
        try testing.expectEqualStrings(mangled, prog.instantiations.items[i].mangled);
        try testing.expectEqualStrings(name, ctx.describe(prog.typeOf(call_expr)));
        try testing.expectEqualStrings(mangled, prog.mangledCall(call_expr).?);
        try testing.expect(prog.fn_sigs.contains(mangled));
        // Every instantiation gets its own cloned declaration/AST nodes.
        try testing.expect(prog.fn_sigs.get(mangled).?.decl != id_fn);
        try testing.expect(prog.instantiations.items[i].fn_decl != null);
        try testing.expect(prog.instantiations.items[i].fn_decl.? != id_fn);
    }
}

test "positive: equivalent generic instantiations are deduplicated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const c1 = try callExpr(a, try ident(a, "id"), &.{try intLit(a, 1)});
    const c2 = try callExpr(a, try ident(a, "id"), &.{try intLit(a, 2)});
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "x", null, c1, false),
        try letStmt(a, "y", null, c2, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "x"), try named(a, "i64"))})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "y"), try named(a, "i64"))})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, null, main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = id_fn }, .{ .fn_decl = main_fn } });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(usize, 1), prog.instantiations.items.len);
    try testing.expectEqualStrings(prog.mangledCall(c1).?, prog.mangledCall(c2).?);
    try testing.expectEqualStrings("id$i32", prog.mangledCall(c1).?);
}

test "positive: self-recursive generic instantiation terminates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rec_fn = try genericFnDecl(a, "rec", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, null, try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try ident(a, "rec"), &.{try ident(a, "x")})),
    }, null));
    const main_body = try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try ident(a, "rec"), &.{try intLit(a, 1)})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, null, main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = rec_fn }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: nested generic calls instantiate both functions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inner_fn = try genericFnDecl(a, "inner", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const outer_fn = try genericFnDecl(a, "outer", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try callExpr(a, try ident(a, "inner"), &.{try ident(a, "x")})),
    }, null));
    const outer_call = try callExpr(a, try ident(a, "outer"), &.{try intLit(a, 5)});
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "v", null, outer_call, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "v"), try named(a, "i64"))})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, null, main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = inner_fn }, .{ .fn_decl = outer_fn }, .{ .fn_decl = main_fn } });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(usize, 2), prog.instantiations.items.len);
    try testing.expect(prog.fn_sigs.contains("outer$i32"));
    try testing.expect(prog.fn_sigs.contains("inner$i32"));
    try testing.expectEqualStrings("i32", ctx.describe(prog.typeOf(outer_call)));
}

test "E0509 monomorphization depth exceeded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = std.ArrayList(ast.Item).init(a);
    const total: usize = 70;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const name = try std.fmt.allocPrint(a, "g{d}", .{i});
        var body: *ast.Block = undefined;
        if (i + 1 < total) {
            const next = try std.fmt.allocPrint(a, "g{d}", .{i + 1});
            const args = try a.alloc(*ast.Expr, 1);
            args[0] = try ident(a, "x");
            const call = try callExpr(a, try ident(a, next), args);
            const stmts = try a.alloc(*ast.Stmt, 1);
            stmts[0] = try exprStmt(a, call);
            body = try mkBlock(a, stmts, null);
        } else {
            body = try mkBlock(a, &.{}, null);
        }
        const params = try a.alloc(ast.Param, 1);
        params[0] = paramDecl("x", try named(a, "T"));
        const generics = try a.alloc(ast.GenericParam, 1);
        generics[0] = genericParam("T", &.{});
        try items.append(.{ .fn_decl = try genericFnDecl(a, name, generics, params, null, body) });
    }
    const main_args = try a.alloc(*ast.Expr, 1);
    main_args[0] = try intLit(a, 1);
    const main_call = try callExpr(a, try ident(a, "g0"), main_args);
    const main_stmts = try a.alloc(*ast.Stmt, 1);
    main_stmts[0] = try exprStmt(a, main_call);
    try items.append(.{ .fn_decl = try fnDecl(a, "main", &.{}, null, try mkBlock(a, main_stmts, null)) });
    var file = try mkFile(a, "main", &.{}, try items.toOwnedSlice());
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0509", 1);
    try expectDiagContains(&diags, "E0509", "depth limit");
}

test "E0509 recursive generic with growing type args is bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `grow<T>` calls `grow(&x)` -> grow$&T -> grow$&&T -> ... distinct
    // instantiations each level; the depth limit must stop the unfold.
    const grow_fn = try genericFnDecl(a, "grow", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, null, try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try ident(a, "grow"), &.{try unaryExpr(a, .addr_of, try ident(a, "x"))})),
    }, null));
    const main_body = try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try ident(a, "grow"), &.{try intLit(a, 1)})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, null, main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = grow_fn }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0509", 1);
}

test "positive: generic function returning !T" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mk_fn = try genericFnDecl(a, "mk", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try errOf(a, try named(a, "T")), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "v", null, try catchExpr(a, try callExpr(a, try ident(a, "mk"), &.{try intLit(a, 5)}), "e", try blockExpr(a, try mkBlock(a, &.{try returnStmt(a, null)}, null))), false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "v"), try named(a, "i64"))})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = mk_fn }, .{ .fn_decl = main_fn } });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(usize, 1), prog.instantiations.items.len);
    try testing.expect(prog.fn_sigs.contains("mk$i32"));
    try testing.expectEqualStrings("!i32", ctx.describe(prog.fn_sigs.get("mk$i32").?.ret));
    try testing.expectEqualStrings("", prog.fn_error_sets.get("mk$i32").?);
}

test "integration: parser->checker generics instantiate 4 types (RFC-0004)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
        \\
        \\fn main() -> !void {
        \\    let v1 = id(1);
        \\    let v2 = id(1 as i64);
        \\    let v3 = id(1.5);
        \\    let v4 = id("hi");
        \\    @print_i(v1 as i64);
        \\    @print_i(v2);
        \\    @print_i(v3 as i64);
        \\    @println(v4);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(usize, 4), prog.instantiations.items.len);

    var main_decl: ?*const ast.FnDecl = null;
    for (file.items) |item| switch (item) {
        .fn_decl => |fd| if (std.mem.eql(u8, fd.name, "main")) {
            main_decl = fd;
        },
        else => {},
    };
    const body = main_decl.?.body.?;
    const expected_names = [_][]const u8{ "i32", "i64", "f64", "str" };
    for (expected_names, 0..) |name, i| {
        const call_expr = body.stmts[i].let_decl.init.?;
        try testing.expectEqualStrings(name, ctx.describe(prog.typeOf(call_expr)));
        try testing.expect(prog.mangledCall(call_expr) != null);
    }
}


// ===========================================================================
// RFC-0005 generic aggregates & methods
// ===========================================================================

fn countAggregateInstantiations(prog: *const types.Program, base_name: []const u8) usize {
    var n: usize = 0;
    for (prog.instantiations.items) |inst| {
        if (inst.kind == .aggregate and std.mem.eql(u8, inst.base_name, base_name)) n += 1;
    }
    return n;
}

test "positive: Box<i32>/Box<str> instances with methods (RFC-0005)" {
    if (!comptime has_aggregate_clone) return error.SkipZigTest;
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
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
        \\
        \\fn main() -> !void {
        \\    var bi: Box<i32> = Box { value: 7 };
        \\    bi.set(9);
        \\    @print_i(bi.get() as i64);
        \\    let bi2: Box<i32> = Box { value: 8 };
        \\    @print_i(bi2.get() as i64);
        \\    let bs: Box<str> = Box { value: "hi" };
        \\    @println(bs.get());
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    try testing.expect(prog.aggregates.contains("Box$i32"));
    try testing.expect(prog.aggregates.contains("Box$str"));
    const b32 = prog.aggregates.get("Box$i32").?;
    const bstr = prog.aggregates.get("Box$str").?;
    try testing.expectEqualStrings("i32", ctx.describe(b32.fields[0].ty));
    try testing.expectEqualStrings("str", ctx.describe(bstr.fields[0].ty));
    try testing.expect(b32.methods.contains("get"));
    try testing.expect(b32.methods.contains("set"));
    try testing.expect(bstr.methods.contains("get"));
    try testing.expect(prog.fn_sigs.contains("Box$i32.get"));
    try testing.expect(prog.fn_sigs.contains("Box$i32.set"));
    try testing.expect(prog.fn_sigs.contains("Box$str.get"));
    // Dedup: two Box<i32> uses but a single i32 instance (+ one str instance).
    try testing.expectEqual(@as(usize, 2), countAggregateInstantiations(&prog, "Box"));
    // Each instance method has its own cloned declaration.
    const get32 = prog.aggregates.get("Box$i32").?.methods.get("get").?;
    const getstr = prog.aggregates.get("Box$str").?.methods.get("get").?;
    try testing.expect(get32 != getstr);
}

test "positive: Pair<i32,str> with swap (RFC-0005)" {
    if (!comptime has_aggregate_clone) return error.SkipZigTest;
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Pair<A, B> {
        \\    first: A
        \\    second: B
        \\
        \\    fn swap(self: &mut Pair<A, B>) -> Pair<B, A> {
        \\        return Pair { first: self.second, second: self.first };
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    var p: Pair<i32, str> = Pair { first: 1, second: "one" };
        \\    let q = p.swap();
        \\    @println(q.first);
        \\    @print_i(q.second as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Pair$i32$str"));
    try testing.expect(prog.aggregates.contains("Pair$str$i32"));
    try testing.expect(prog.fn_sigs.contains("Pair$i32$str.swap"));
}

test "positive: nested generic aggregate Box<Box<i32>>" {
    if (!comptime has_aggregate_clone) return error.SkipZigTest;
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Box<T> {
        \\    value: T
        \\    fn get(self: &Box<T>) -> T {
        \\        return self.value;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let bb: Box<Box<i32>> = Box { value: Box { value: 99 } };
        \\    @print_i(bb.get().get() as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Box$i32"));
    try testing.expect(prog.aggregates.contains("Box$Box$i32"));
    const inner_inst = prog.aggregates.get("Box$Box$i32").?;
    try testing.expectEqualStrings("Box$i32", ctx.describe(inner_inst.fields[0].ty));
}

test "positive: generic function returning a generic aggregate" {
    if (!comptime has_aggregate_clone) return error.SkipZigTest;
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Box<T> {
        \\    value: T
        \\    fn get(self: &Box<T>) -> T {
        \\        return self.value;
        \\    }
        \\}
        \\
        \\fn make_box<T>(v: T) -> Box<T> {
        \\    return Box { value: v };
        \\}
        \\
        \\fn main() -> !void {
        \\    let b = make_box(5);
        \\    @print_i(b.get() as i64);
        \\    let s = make_box("boxed");
        \\    @println(s.get());
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Box$i32"));
    try testing.expect(prog.aggregates.contains("Box$str"));
    try testing.expect(prog.fn_sigs.contains("make_box$i32"));
    try testing.expect(prog.fn_sigs.contains("make_box$str"));
}

test "positive: generic enum Maybe<T> literal + match" {
    if (!comptime has_aggregate_clone) return error.SkipZigTest;
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\enum Maybe<T> {
        \\    none
        \\    some(T)
        \\}
        \\
        \\fn main() -> !void {
        \\    let a: Maybe<i32> = .some(3);
        \\    match a {
        \\        .none => { @println("none"); }
        \\        .some(v) => { @print_i(v as i64); }
        \\    }
        \\    let b: Maybe<str> = .none;
        \\    match b {
        \\        .none => { @println("none"); }
        \\        .some(s) => { @println(s); }
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    const parsed = parser.parseFile(a, source, &parse_diags) catch {
        // Parser support for `enum Maybe<T>` is landing in parallel; skip until then.
        for (parse_diags.items.items) |d| std.debug.print("parse diagnostic [{s}] {s}\n", .{ d.code, d.message });
        return error.SkipZigTest;
    };
    var file = parsed;
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.enums.contains("Maybe$i32"));
    try testing.expect(prog.enums.contains("Maybe$str"));
    const m32 = prog.enums.get("Maybe$i32").?;
    try testing.expectEqual(@as(usize, 2), m32.variants.len);
    try testing.expect(m32.variants[1].payload != null);
    try testing.expectEqualStrings("i32", ctx.describe(m32.variants[1].payload.?));
    const mstr = prog.enums.get("Maybe$str").?;
    try testing.expectEqualStrings("str", ctx.describe(mstr.variants[1].payload.?));
}

test "E0502 generic aggregate without expected type" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Box<T> {
        \\    value: T
        \\}
        \\
        \\fn main() -> !void {
        \\    let b = Box { value: 1 };
        \\    @print_i(b.value as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0502", 1);
}

test "E0501 generic aggregate constraint not satisfied" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct NotOrdered {
        \\    x: i32
        \\}
        \\
        \\struct Sorted<T: Ordered> {
        \\    value: T
        \\}
        \\
        \\fn main() -> !void {
        \\    let s: Sorted<NotOrdered> = Sorted { value: NotOrdered { x: 1 } };
        \\    @print_i(s.value.x as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0501", 1);
}

test "E0500 generic aggregate used without type arguments" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Box<T> {
        \\    value: T
        \\}
        \\
        \\struct Holder {
        \\    inner: Box
        \\}
        \\
        \\fn main() -> !void {
        \\    @println("unreachable");
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0500", 1);
}

test "positive: generic method declaration on generic aggregate (RFC-0007)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Box<T> {
        \\    value: T
        \\    fn map<U>(self: &Box<T>, u: U) -> U {
        \\        return u;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let b: Box<i32> = Box { value: 1 };
        \\    @print_i(b.value as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Box$i32"));
}

// RFC-0006 dyn dispatch & interface consistency
// ===========================================================================

test "positive: dyn coercion, dyn method calls, ?dyn and Program maps" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\    fn scale(self: &mut Self, k: f64) -> void;
        \\}
        \\
        \\struct Point {
        \\    x: f64
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return self.x;
        \\    }
        \\    fn scale(self: &mut Point, k: f64) -> void {
        \\        self.x = self.x * k;
        \\    }
        \\}
        \\
        \\fn area_of(s: dyn Shape) -> f64 {
        \\    return s.area();
        \\}
        \\
        \\fn main() -> !void {
        \\    var p = Point { x: 2.0 };
        \\    let d: dyn Shape = &p;
        \\    @print_f(d.area());
        \\    @print_f(area_of(&p));
        \\    let e: dyn Shape = d;
        \\    @print_f(e.area());
        \\    let od: ?dyn Shape = &p;
        \\    if (od) |dd| {
        \\        @print_f(dd.area());
        \\    }
        \\    var p2 = Point { x: 3.0 };
        \\    var dm: dyn Shape = &mut p2;
        \\    dm.scale(2.0);
        \\    @print_f(dm.area());
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    try testing.expect(prog.dyn_interfaces.contains("Shape"));
    try testing.expectEqual(@as(usize, 1), prog.impls.items.len);
    const impl = prog.impls.items[0];
    try testing.expectEqualStrings("Shape", impl.interface);
    try testing.expectEqualStrings("Point", impl.target);
    try testing.expectEqual(@as(usize, 2), impl.methods.len);
    try testing.expectEqualStrings("area", impl.methods[0].name);
    try testing.expectEqualStrings("Point.area", impl.methods[0].fn_key);
    try testing.expectEqualStrings("scale", impl.methods[1].name);
    try testing.expectEqualStrings("Point.scale", impl.methods[1].fn_key);
    const iface = prog.interfaces.get("Shape").?;
    try testing.expectEqual(@as(usize, 2), iface.method_names.len);
    try testing.expectEqualStrings("area", iface.method_names[0]);
    try testing.expectEqualStrings("scale", iface.method_names[1]);
}

test "positive: ImplInfo order follows interface declaration order" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface I {
        \\    fn first(self: &Self) -> i32;
        \\    fn second(self: &Self) -> i32;
        \\}
        \\
        \\struct T {
        \\    v: i32
        \\}
        \\
        \\impl I for T {
        \\    fn second(self: &T) -> i32 {
        \\        return self.v;
        \\    }
        \\    fn first(self: &T) -> i32 {
        \\        return self.v;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let t = T { v: 1 };
        \\    let d: dyn I = &t;
        \\    @print_i(d.first() as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    const impl = prog.impls.items[0];
    try testing.expectEqual(@as(usize, 2), impl.methods.len);
    try testing.expectEqualStrings("first", impl.methods[0].name);
    try testing.expectEqualStrings("T.first", impl.methods[0].fn_key);
    try testing.expectEqualStrings("second", impl.methods[1].name);
    try testing.expectEqualStrings("T.second", impl.methods[1].fn_key);
}

test "E0705 dyn construction from a type without impl" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
        \\struct Circle {
        \\    r: f64
        \\}
        \\
        \\fn main() -> !void {
        \\    let c = Circle { r: 1.0 };
        \\    let d: dyn Shape = &c;
        \\    @print_f(d.area());
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0705", 1);
    try expectDiagContains(&diags, "E0705", "does not implement");
}

test "E0705 dyn construction from a concrete value" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
        \\struct Point {
        \\    x: f64
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return self.x;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Point { x: 1.0 };
        \\    let d: dyn Shape = p;
        \\    @print_f(d.area());
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0705", 1);
    try expectDiagContains(&diags, "E0705", "borrow");
}

test "E0202 dyn downcast is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
        \\struct Point {
        \\    x: f64
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return self.x;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Point { x: 1.0 };
        \\    let d: dyn Shape = &p;
        \\    let back: Point = d;
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "downcast");
}

test "E0202 impl missing an interface method" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface I {
        \\    fn first(self: &Self) -> i32;
        \\    fn second(self: &Self) -> i32;
        \\}
        \\
        \\struct T {
        \\    v: i32
        \\}
        \\
        \\impl I for T {
        \\    fn first(self: &T) -> i32 {
        \\        return self.v;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    @println("x");
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "does not implement method");
}

test "E0704 duplicate impl" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
        \\struct Point {
        \\    x: f64
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return self.x;
        \\    }
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return self.x;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    @println("x");
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0704", 1);
    try testing.expectEqual(@as(usize, 1), prog.impls.items.len);
}

test "E0706 interface with Self outside the receiver cannot be dyn" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Orderable {
        \\    fn less(self: &Self, other: &Self) -> bool;
        \\}
        \\
        \\struct N {
        \\    v: i32
        \\}
        \\
        \\impl Orderable for N {
        \\    fn less(self: &N, other: &N) -> bool {
        \\        return self.v < other.v;
        \\    }
        \\}
        \\
        \\fn use_it(o: dyn Orderable) -> void {
        \\    @print_b(o.less(o));
        \\}
        \\
        \\fn main() -> !void {
        \\    let n = N { v: 1 };
        \\    use_it(&n);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0706", 1);
    try expectDiagContains(&diags, "E0706", "Self");
}

test "E0706 interface with a generic method cannot be dyn" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Mapper {
        \\    fn map<U>(self: &Self, u: U) -> U;
        \\}
        \\
        \\struct M {
        \\    v: i32
        \\}
        \\
        \\impl Mapper for M {
        \\    fn map<U>(self: &M, u: U) -> U {
        \\        return u;
        \\    }
        \\}
        \\
        \\fn use_it(m: dyn Mapper) -> void {
        \\    @println("m");
        \\}
        \\
        \\fn main() -> !void {
        \\    let m = M { v: 1 };
        \\    use_it(&m);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0706", 1);
}

test "E0203 dyn method does not exist" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> f64;
        \\}
        \\
        \\struct Point {
        \\    x: f64
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> f64 {
        \\        return self.x;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Point { x: 1.0 };
        \\    let d: dyn Shape = &p;
        \\    @print_f(d.perimeter());
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0203", 1);
}

test "E0202 dyn method argument type mismatch" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn scale(self: &Self, k: f64) -> void;
        \\}
        \\
        \\struct Point {
        \\    x: f64
        \\}
        \\
        \\impl Shape for Point {
        \\    fn scale(self: &Point, k: f64) -> void {
        \\        @print_f(k);
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Point { x: 1.0 };
        \\    let d: dyn Shape = &p;
        \\    d.scale(1);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectCodeCount(&diags, "E0202", 1);
}


// ===========================================================================
// RFC-0007 explicit type arguments & generic methods
// ===========================================================================

test "positive: turbofish explicit type args and dedupe with inference" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const make_fn = try genericFnDecl(a, "make", &.{genericParam("T", &.{})}, &.{}, try optOf(a, try named(a, "T")), try mkBlock(a, &.{
        try returnStmt(a, try nullLit(a)),
    }, null));
    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));

    const make_i32 = try callExprT(a, try ident(a, "make"), &.{try named(a, "i32")}, &.{});
    const make_str = try callExprT(a, try ident(a, "make"), &.{try named(a, "str")}, &.{});
    const id_i64 = try callExprT(a, try ident(a, "id"), &.{try named(a, "i64")}, &.{try intLit(a, 1)});
    const id_infer = try callExpr(a, try ident(a, "id"), &.{try intLit(a, 2)});
    const id_i64_again = try callExprT(a, try ident(a, "id"), &.{try named(a, "i64")}, &.{try intLit(a, 3)});

    const main_body = try mkBlock(a, &.{
        try letStmt(a, "a", null, make_i32, false),
        try letStmt(a, "b", null, make_str, false),
        try letStmt(a, "c", null, id_i64, false),
        try letStmt(a, "d", null, id_infer, false),
        try letStmt(a, "e", null, id_i64_again, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "c"), try named(a, "i64"))})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "d"), try named(a, "i64"))})),
    }, null);
    const main_fn = try fnDecl(a, "main", &.{}, null, main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = make_fn }, .{ .fn_decl = id_fn }, .{ .fn_decl = main_fn } });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    try testing.expectEqual(@as(usize, 4), prog.instantiations.items.len);
    try testing.expect(prog.fn_sigs.contains("make$i32"));
    try testing.expect(prog.fn_sigs.contains("make$str"));
    try testing.expect(prog.fn_sigs.contains("id$i64"));
    try testing.expect(prog.fn_sigs.contains("id$i32"));
    try testing.expectEqualStrings("?i32", ctx.describe(prog.typeOf(make_i32)));
    try testing.expectEqualStrings("?str", ctx.describe(prog.typeOf(make_str)));
    try testing.expectEqualStrings("i64", ctx.describe(prog.typeOf(id_i64)));
    try testing.expectEqualStrings("i32", ctx.describe(prog.typeOf(id_infer)));
    // Turbofish and inference for the same (fn, type args) share one instance.
    try testing.expectEqualStrings(prog.mangledCall(id_i64).?, prog.mangledCall(id_i64_again).?);
    try testing.expectEqualStrings("id$i64", prog.mangledCall(id_i64).?);
}

test "E0500 explicit type argument count mismatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const bad_call = try callExprT(a, try ident(a, "id"), &.{ try named(a, "i32"), try named(a, "str") }, &.{try intLit(a, 1)});
    const main_body = try mkBlock(a, &.{try letStmt(a, "v", null, bad_call, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = id_fn }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 1);
}

test "E0500 explicit type args on a non-generic function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try fnDecl(a, "plain", &.{paramDecl("x", try i32T(a))}, try i32T(a), try mkBlock(a, &.{try returnStmt(a, try ident(a, "x"))}, null));
    const bad_call = try callExprT(a, try ident(a, "plain"), &.{try i32T(a)}, &.{try intLit(a, 1)});
    const main_body = try mkBlock(a, &.{try letStmt(a, "v", null, bad_call, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = plain }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 1);
}

test "E0501 explicit type argument constraint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .struct_, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const mx = try genericFnDecl(a, "mx", &.{genericParam("T", &.{"Ordered"})}, &.{ paramDecl("a", try named(a, "T")), paramDecl("b", try named(a, "T")) }, try named(a, "T"), try mkBlock(a, &.{try returnStmt(a, try ident(a, "a"))}, null));
    const bad_call = try callExprT(a, try ident(a, "mx"), &.{try named(a, "B")}, &.{
        try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}),
        try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 2))}),
    });
    const main_body = try mkBlock(a, &.{try letStmt(a, "v", null, bad_call, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = mx },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
}

test "positive: explicit struct init Box<i32>{...}" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try structDeclEx(a, .struct_, "Box", &.{fieldDecl(a, "value", try named(a, "T"))}, &.{});
    box.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const init = try structInitExprT(a, "Box", &.{try i32T(a)}, &.{try fieldInit(a, "value", try intLit(a, 7))});
    const main_body = try mkBlock(a, &.{try letStmt(a, "b", null, init, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = box }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Box$i32"));
    try testing.expectEqualStrings("Box$i32", ctx.describe(prog.typeOf(init)));
    try testing.expectEqualStrings("i32", ctx.describe(prog.aggregates.get("Box$i32").?.fields[0].ty));
}

test "E0202 explicit struct init conflicts with expected type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try structDeclEx(a, .struct_, "Box", &.{fieldDecl(a, "value", try named(a, "T"))}, &.{});
    box.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const init = try structInitExprT(a, "Box", &.{try i32T(a)}, &.{try fieldInit(a, "value", try intLit(a, 7))});
    const main_body = try mkBlock(a, &.{try letStmt(a, "b", try namedArgs(a, "Box", &.{try named(a, "str")}), init, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = box }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "explicit type arguments");
}

test "E0500 explicit struct init on a non-generic type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try structDeclEx(a, .struct_, "P", &.{fieldDecl(a, "x", try i32T(a))}, &.{});
    const init = try structInitExprT(a, "P", &.{try i32T(a)}, &.{try fieldInit(a, "x", try intLit(a, 1))});
    const main_body = try mkBlock(a, &.{try letStmt(a, "p", null, init, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = p }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 1);
}

test "positive: @sizeOf with type arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const iface_method = try fnDeclEx(a, "area", &.{selfParam(try refOf(a, try named(a, "Self"), false))}, try named(a, "f64"), null, .private, &.{}, &.{});
    const iface = try interfaceDecl(a, "Shape", &.{iface_method});
    const s_i32 = try builtinExprT(a, "@sizeOf", try i32T(a), &.{});
    const s_dyn = try builtinExprT(a, "@sizeOf", try named(a, "dyn Shape"), &.{});
    const s_arr = try builtinExprT(a, "@sizeOf", try arrayOf(a, 16, try i32T(a)), &.{});
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "n1", null, s_i32, false),
        try letStmt(a, "n2", null, s_dyn, false),
        try letStmt(a, "n3", null, s_arr, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .interface_decl = iface }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    const usize_ty = try ctx.add(.{ .int = .{ .bits = 64, .signed = false } });
    try testing.expectEqual(usize_ty, prog.typeOf(s_i32));
    try testing.expectEqual(usize_ty, prog.typeOf(s_dyn));
    try testing.expectEqual(usize_ty, prog.typeOf(s_arr));
    try testing.expect(prog.dyn_interfaces.contains("Shape"));
}

test "positive: generic method Box<i32>.with<U> (infer, explicit, dedupe)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pair = try structDeclEx(a, .struct_, "Pair", &.{
        fieldDecl(a, "first", try named(a, "A")),
        fieldDecl(a, "second", try named(a, "B")),
    }, &.{});
    // struct Pair<A, B> generics must be set: rebuild via decl generics field.
    pair.generics = try a.dupe(ast.GenericParam, &.{ genericParam("A", &.{}), genericParam("B", &.{}) });

    const with_ret = try namedArgs(a, "Pair", &.{ try named(a, "T"), try named(a, "U") });
    const with_body = try mkBlock(a, &.{
        try returnStmt(a, try structInitExpr(a, "Pair", &.{
            try fieldInit(a, "first", try fieldExpr(a, try selfRef(a), "value")),
            try fieldInit(a, "second", try ident(a, "other")),
        })),
    }, null);
    const with_method = try genericFnDecl(a, "with", &.{genericParam("U", &.{})}, &.{
        selfParam(try refOf(a, try namedArgs(a, "Box", &.{try named(a, "T")}), false)),
        paramDecl("other", try named(a, "U")),
    }, with_ret, with_body);
    const box = try structDeclEx(a, .struct_, "Box", &.{fieldDecl(a, "value", try named(a, "T"))}, &.{with_method});
    box.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});

    const b_init = try structInitExpr(a, "Box", &.{try fieldInit(a, "value", try intLit(a, 7))});
    const b_decl_ty = try namedArgs(a, "Box", &.{try i32T(a)});
    const with_infer = try callExpr(a, try fieldExpr(a, try ident(a, "b"), "with"), &.{try strLit(a, "x")});
    const with_explicit = try callExprT(a, try fieldExpr(a, try ident(a, "b"), "with"), &.{try named(a, "str")}, &.{try strLit(a, "y")});
    const with_f64 = try callExprT(a, try fieldExpr(a, try ident(a, "b"), "with"), &.{try named(a, "f64")}, &.{try floatLit(a, "1.5")});

    const main_body = try mkBlock(a, &.{
        try letStmt(a, "b", b_decl_ty, b_init, false),
        try letStmt(a, "p1", null, with_infer, false),
        try letStmt(a, "p2", null, with_explicit, false),
        try letStmt(a, "p3", null, with_f64, false),
        try exprStmt(a, try builtinExpr(a, "@println", &.{try fieldExpr(a, try ident(a, "p1"), "second")})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try fieldExpr(a, try ident(a, "p1"), "first"), try named(a, "i64"))})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = pair },
        .{ .struct_decl = box },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });

    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Box$i32"));
    try testing.expect(prog.aggregates.contains("Pair$i32$str"));
    try testing.expect(prog.aggregates.contains("Pair$i32$f64"));
    try testing.expect(prog.fn_sigs.contains("Box$i32.with$str"));
    try testing.expect(prog.fn_sigs.contains("Box$i32.with$f64"));
    try testing.expectEqualStrings("Pair$i32$str", ctx.describe(prog.typeOf(with_infer)));
    try testing.expectEqualStrings("Box$i32.with$str", prog.mangledCall(with_infer).?);
    try testing.expectEqualStrings(prog.mangledCall(with_infer).?, prog.mangledCall(with_explicit).?);
    // infer(str) + explicit(str) dedupe -> one entry; f64 -> second entry.
    var method_insts: usize = 0;
    for (prog.instantiations.items) |inst| {
        if (inst.kind == .func and std.mem.eql(u8, inst.base_name, "Box$i32.with")) method_insts += 1;
    }
    try testing.expectEqual(@as(usize, 2), method_insts);
}

test "positive: generic method on a non-generic aggregate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wrap = try genericFnDecl(a, "wrap", &.{genericParam("U", &.{})}, &.{
        selfParam(try refOf(a, try named(a, "Counter"), false)),
        paramDecl("u", try named(a, "U")),
    }, try named(a, "U"), try mkBlock(a, &.{try returnStmt(a, try ident(a, "u"))}, null));
    const counter = try structDeclEx(a, .struct_, "Counter", &.{fieldDecl(a, "value", try i32T(a))}, &.{wrap});
    const init = try structInitExpr(a, "Counter", &.{try fieldInit(a, "value", try intLit(a, 1))});
    const call = try callExpr(a, try fieldExpr(a, try ident(a, "c"), "wrap"), &.{try intLit(a, 5)});
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "c", null, init, false),
        try letStmt(a, "x", null, call, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "x"), try named(a, "i64"))})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = counter }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.fn_sigs.contains("Counter.wrap$i32"));
    try testing.expectEqualStrings("Counter.wrap$i32", prog.mangledCall(call).?);
}

test "E0502 generic method type parameter cannot be inferred" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none_method = try genericFnDecl(a, "none", &.{genericParam("U", &.{})}, &.{
        selfParam(try refOf(a, try namedArgs(a, "Box", &.{try named(a, "T")}), false)),
    }, try optOf(a, try named(a, "U")), try mkBlock(a, &.{try returnStmt(a, try nullLit(a))}, null));
    const box = try structDeclEx(a, .struct_, "Box", &.{fieldDecl(a, "value", try named(a, "T"))}, &.{none_method});
    box.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const b_init = try structInitExpr(a, "Box", &.{try fieldInit(a, "value", try intLit(a, 7))});
    const call = try callExpr(a, try fieldExpr(a, try ident(a, "b"), "none"), &.{});
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "b", try namedArgs(a, "Box", &.{try i32T(a)}), b_init, false),
        try letStmt(a, "x", null, call, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = box }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0502", 1);
}

test "E0500 partial explicit type args on generic method" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair_method = try genericFnDecl(a, "pair", &.{ genericParam("U", &.{}), genericParam("V", &.{}) }, &.{
        selfParam(try refOf(a, try namedArgs(a, "Box", &.{try named(a, "T")}), false)),
        paramDecl("u", try named(a, "U")),
        paramDecl("v", try named(a, "V")),
    }, try named(a, "U"), try mkBlock(a, &.{try returnStmt(a, try ident(a, "u"))}, null));
    const box = try structDeclEx(a, .struct_, "Box", &.{fieldDecl(a, "value", try named(a, "T"))}, &.{pair_method});
    box.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const b_init = try structInitExpr(a, "Box", &.{try fieldInit(a, "value", try intLit(a, 7))});
    const call = try callExprT(a, try fieldExpr(a, try ident(a, "b"), "pair"), &.{try named(a, "str")}, &.{ try strLit(a, "x"), try intLit(a, 1) });
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "b", try namedArgs(a, "Box", &.{try i32T(a)}), b_init, false),
        try letStmt(a, "x", null, call, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = box }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 1);
}


test "integration: parser->checker turbofish, explicit init, @sizeOf, generic method (RFC-0007)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Pair<A, B> {
        \\    first: A
        \\    second: B
        \\}
        \\
        \\struct Box<T> {
        \\    value: T
        \\
        \\    fn with<U>(self: &Box<T>, other: U) -> Pair<T, U> {
        \\        return Pair { first: self.value, second: other };
        \\    }
        \\}
        \\
        \\fn make<T>() -> ?T {
        \\    return null;
        \\}
        \\
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
        \\
        \\fn main() -> !void {
        \\    let a = make<i32>();
        \\    let b = make<str>();
        \\    let c = id<i64>(1);
        \\    let d = id(2);
        \\    let bx = Box<i32> { value: 7 };
        \\    let p1 = bx.with("hi");
        \\    let p2 = bx.with<str>("yo");
        \\    let n = @sizeOf(i32);
        \\    @print_i(n as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    try testing.expect(prog.aggregates.contains("Box$i32"));
    try testing.expect(prog.aggregates.contains("Pair$i32$str"));
    try testing.expect(prog.fn_sigs.contains("make$i32"));
    try testing.expect(prog.fn_sigs.contains("make$str"));
    try testing.expect(prog.fn_sigs.contains("id$i64"));
    try testing.expect(prog.fn_sigs.contains("id$i32"));
    try testing.expect(prog.fn_sigs.contains("Box$i32.with$str"));

    var main_decl: ?*const ast.FnDecl = null;
    for (file.items) |item| switch (item) {
        .fn_decl => |fd| if (std.mem.eql(u8, fd.name, "main")) {
            main_decl = fd;
        },
        else => {},
    };
    const body = main_decl.?.body.?;
    const a_init = body.stmts[0].let_decl.init.?;
    const c_init = body.stmts[2].let_decl.init.?;
    const d_init = body.stmts[3].let_decl.init.?;
    const bx_init = body.stmts[4].let_decl.init.?;
    const p1_init = body.stmts[5].let_decl.init.?;
    const p2_init = body.stmts[6].let_decl.init.?;
    const n_init = body.stmts[7].let_decl.init.?;
    try testing.expectEqualStrings("?i32", ctx.describe(prog.typeOf(a_init)));
    try testing.expectEqualStrings("i64", ctx.describe(prog.typeOf(c_init)));
    try testing.expectEqualStrings("i32", ctx.describe(prog.typeOf(d_init)));
    try testing.expectEqualStrings("Box$i32", ctx.describe(prog.typeOf(bx_init)));
    try testing.expectEqualStrings("Pair$i32$str", ctx.describe(prog.typeOf(p1_init)));
    try testing.expectEqualStrings("make$i32", prog.mangledCall(a_init).?);
    try testing.expectEqualStrings("Box$i32.with$str", prog.mangledCall(p1_init).?);
    try testing.expectEqualStrings(prog.mangledCall(p1_init).?, prog.mangledCall(p2_init).?);
    const usize_ty = try ctx.add(.{ .int = .{ .bits = 64, .signed = false } });
    try testing.expectEqual(usize_ty, prog.typeOf(n_init));
}


// ===========================================================================
// RFC-0009 structured concurrency v1 (scope / spawn / detach)
// ===========================================================================

test "positive: scope, nested scope, spawn and detach" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const worker_body = try mkBlock(a, &.{
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "n"), try named(a, "i64"))})),
    }, null);
    const worker = try fnDecl(a, "worker", &.{paramDecl("n", try i32T(a))}, null, worker_body);

    const inner_scope = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try intLit(a, 3)}), false),
    }, null));
    const outer_scope = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try intLit(a, 1)}), false),
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try intLit(a, 2)}), false),
        try exprStmt(a, inner_scope),
    }, null));
    const main_body = try mkBlock(a, &.{
        try exprStmt(a, outer_scope),
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try intLit(a, 4)}), true),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = worker }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0710 spawn outside a scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const worker = try fnDecl(a, "worker", &.{paramDecl("n", try i32T(a))}, null, try mkBlock(a, &.{}, null));
    const main_body = try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try intLit(a, 1)}), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = worker }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0710", 1);
}

test "E0711 fallible spawn in a non-fallible function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failing = try fnDecl(a, "failing", &.{paramDecl("n", try i32T(a))}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, null)}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "failing"), &.{try intLit(a, 1)}), false),
    }, null));
    const outer_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = failing }, .{ .fn_decl = try fnDecl(a, "outer", &.{}, null, outer_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0711", 1);
}

test "positive: fallible spawn in a fallible function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failing = try fnDecl(a, "failing", &.{paramDecl("n", try i32T(a))}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, null)}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "failing"), &.{try intLit(a, 1)}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = failing }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0712 detach target must be non-fallible and return void" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failing = try fnDecl(a, "failing", &.{}, try errOf(a, try named(a, "void")), try mkBlock(a, &.{try returnStmt(a, null)}, null));
    const nonvoid = try fnDecl(a, "nonvoid", &.{paramDecl("n", try i32T(a))}, try i32T(a), try mkBlock(a, &.{try returnStmt(a, try ident(a, "n"))}, null));
    const main_body = try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "failing"), &.{}), true),
        try spawnStmt(a, try callExpr(a, try ident(a, "nonvoid"), &.{try intLit(a, 1)}), true),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = failing }, .{ .fn_decl = nonvoid }, .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0712", 2);
}

test "E0713 spawn target is a function value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const worker = try fnDecl(a, "worker", &.{paramDecl("n", try i32T(a))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try letStmt(a, "f", null, try ident(a, "worker"), false),
        try spawnStmt(a, try callExpr(a, try ident(a, "f"), &.{try intLit(a, 1)}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = worker }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0713", 1);
}

test "E0713 spawn target is not a call expression" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const worker = try fnDecl(a, "worker", &.{paramDecl("n", try i32T(a))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try ident(a, "worker"), true),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = worker }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0713", 1);
}

test "E0714 scope used as a value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{}, null));
    const main_body = try mkBlock(a, &.{try letStmt(a, "x", null, scope_expr, false)}, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0714", 1);
}

test "spawn/detach argument moves are tracked in the parent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .class, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const consume = try fnDecl(a, "consume", &.{paramDecl("b", try named(a, "B"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "consume"), &.{try ident(a, "b")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "b", null, try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}), false),
        try exprStmt(a, scope_expr),
        try letStmt(a, "n", null, try fieldExpr(a, try ident(a, "b"), "len"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = consume },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0302", 1);
}

test "detach argument moves are tracked in the parent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .class, "B", &.{fieldDecl(a, "len", try named(a, "usize"))}, &.{});
    const consume = try fnDecl(a, "consume", &.{paramDecl("b", try named(a, "B"))}, null, try mkBlock(a, &.{}, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "b", null, try structInitExpr(a, "B", &.{try fieldInit(a, "len", try intLit(a, 1))}), false),
        try spawnStmt(a, try callExpr(a, try ident(a, "consume"), &.{try ident(a, "b")}), true),
        try letStmt(a, "n", null, try fieldExpr(a, try ident(a, "b"), "len"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = consume },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0302", 1);
}

test "positive: generic spawn records call_mangled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const work = try genericFnDecl(a, "work", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, null, try mkBlock(a, &.{
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try intLit(a, 1)})),
    }, null));
    const spawn_call = try callExpr(a, try ident(a, "work"), &.{try intLit(a, 7)});
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, spawn_call, false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .fn_decl = work }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqualStrings("work$i32", prog.mangledCall(spawn_call).?);
}

test "positive: spawn a static method inside a scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bump = try fnDecl(a, "bump", &.{selfParam(try refOf(a, try named(a, "Counter"), true))}, null, try mkBlock(a, &.{
        try assignStmt(a, try fieldExpr(a, try selfRef(a), "value"), try binaryExpr(a, .add, try fieldExpr(a, try selfRef(a), "value"), try intLit(a, 1))),
    }, null));
    const counter = try structDeclEx(a, .struct_, "Counter", &.{fieldDecl(a, "value", try i32T(a))}, &.{bump});
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try fieldExpr(a, try ident(a, "c"), "bump"), &.{}), false),
    }, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "c", null, try structInitExpr(a, "Counter", &.{try fieldInit(a, "value", try intLit(a, 0))}), true),
        try exprStmt(a, scope_expr),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = counter }, .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}


test "integration: parser->checker scope/spawn/detach (RFC-0009)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn worker(n: i32) -> void {
        \\    @print_i(n as i64);
        \\}
        \\
        \\fn work_gen<T>(x: T) -> void {
        \\    @print_i(1);
        \\}
        \\
        \\fn failing(n: i32) -> !void {
        \\    return;
        \\}
        \\
        \\fn main() -> !void {
        \\    scope {
        \\        spawn worker(1);
        \\        spawn work_gen(2);
        \\        spawn failing(3);
        \\        scope {
        \\            spawn worker(4);
        \\        }
        \\    }
        \\    detach worker(5);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);

    var main_decl: ?*const ast.FnDecl = null;
    for (file.items) |item| switch (item) {
        .fn_decl => |fd| if (std.mem.eql(u8, fd.name, "main")) {
            main_decl = fd;
        },
        else => {},
    };
    const body = main_decl.?.body.?;
    const outer_scope = body.stmts[0].expr_stmt.expr.scope_block.body;
    const generic_spawn = outer_scope.stmts[1].spawn_stmt;
    const generic_call = generic_spawn.callee;
    try testing.expectEqualStrings("work_gen$i32", prog.mangledCall(generic_call).?);
    // The nested `scope { ... }` is the last item of the outer scope body, so
    // the parser represents it as the block tail expression.
    const nested_scope = outer_scope.tail.?.scope_block;
    try testing.expectEqual(@as(usize, 1), nested_scope.body.stmts.len);
    // detach at the end of main
    try testing.expect(body.stmts[1].spawn_stmt.detach);
}


test "positive: &field as *mut T cast inside unsafe (std.sync bridge)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const atomic = try structDeclEx(a, .class, "AtomicI32", &.{fieldDecl(a, "value", try i32T(a))}, &.{});
    const cast = try castExpr(a, try unaryExpr(a, .addr_of, try fieldExpr(a, try ident(a, "a"), "value")), try rawPtrOf(a, try i32T(a), true));
    const mut_ref = try unaryExpr(a, .addr_of_mut, try ident(a, "x"));
    const cast_mut = try castExpr(a, mut_ref, try rawPtrOf(a, try i32T(a), true));
    const unsafe_body = try mkBlock(a, &.{
        try letStmt(a, "p", try rawPtrOf(a, try i32T(a), true), cast, false),
        try letStmt(a, "q", try rawPtrOf(a, try i32T(a), true), cast_mut, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "p"), try named(a, "i64"))})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "q"), try named(a, "i64"))})),
    }, null);
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "a", null, try structInitExpr(a, "AtomicI32", &.{try fieldInit(a, "value", try intLit(a, 1))}), false),
        try letStmt(a, "x", try i32T(a), try intLit(a, 2), true),
        try exprStmt(a, try unsafeBlockExpr(a, unsafe_body)),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = atomic },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0701 reference-to-raw-pointer cast outside unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const atomic = try structDeclEx(a, .class, "AtomicI32", &.{fieldDecl(a, "value", try i32T(a))}, &.{});
    const cast = try castExpr(a, try unaryExpr(a, .addr_of, try fieldExpr(a, try ident(a, "a"), "value")), try rawPtrOf(a, try i32T(a), true));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "a", null, try structInitExpr(a, "AtomicI32", &.{try fieldInit(a, "value", try intLit(a, 1))}), false),
        try letStmt(a, "p", try rawPtrOf(a, try i32T(a), true), cast, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = atomic },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0701", 1);
}


// ===========================================================================
// RFC-0010 channel std support: raw-pointer casts/read/write,
// @sizeOf(T) in generic functions, generic functions returning !Channel<T>
// ===========================================================================

test "positive: raw pointer read/write and pointer casts inside unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mut_ref = try unaryExpr(a, .addr_of_mut, try ident(a, "x"));
    const p_cast = try castExpr(a, mut_ref, try rawPtrOf(a, try i32T(a), true));
    const write_stmt = try assignStmt(a, try unaryExpr(a, .deref, try ident(a, "p")), try intLit(a, 2));
    const q_cast = try castExpr(a, try ident(a, "p"), try rawPtrOf(a, try named(a, "u8"), true));
    const p2_cast = try castExpr(a, try ident(a, "q"), try rawPtrOf(a, try i32T(a), true));
    const read_print = try exprStmt(a, try builtinExpr(a, "@print_i", &.{
        try castExpr(a, try unaryExpr(a, .deref, try ident(a, "p2")), try named(a, "i64")),
    }));
    const unsafe_body = try mkBlock(a, &.{
        try letStmt(a, "p", try rawPtrOf(a, try i32T(a), true), p_cast, false),
        write_stmt,
        try letStmt(a, "q", try rawPtrOf(a, try named(a, "u8"), true), q_cast, false),
        try letStmt(a, "p2", try rawPtrOf(a, try i32T(a), true), p2_cast, false),
        read_print,
    }, null);
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "x", try i32T(a), try intLit(a, 1), true),
        try exprStmt(a, try unsafeBlockExpr(a, unsafe_body)),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) }});
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0701 raw pointer write outside unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const write_fn = try fnDecl(a, "write", &.{paramDecl("p", try rawPtrOf(a, try i32T(a), true))}, null, try mkBlock(a, &.{
        try assignStmt(a, try unaryExpr(a, .deref, try ident(a, "p")), try intLit(a, 1)),
    }, null));
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = write_fn }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0701", 1);
}

test "positive: [*]u8 as *mut T + write/read inside unsafe (channel temp buffer)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alloc_call = try builtinExpr(a, "@alloc", &.{try ident(a, "n")});
    const catch_alloc = try catchExpr(a, alloc_call, "e", try blockExpr(a, try mkBlock(a, &.{try returnStmt(a, null)}, null)));
    const cast = try castExpr(a, try ident(a, "buf"), try rawPtrOf(a, try i32T(a), true));
    const unsafe_body = try mkBlock(a, &.{
        try letStmt(a, "p", try rawPtrOf(a, try i32T(a), true), cast, false),
        try assignStmt(a, try unaryExpr(a, .deref, try ident(a, "p")), try intLit(a, 7)),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{
            try castExpr(a, try unaryExpr(a, .deref, try ident(a, "p")), try named(a, "i64")),
        })),
    }, null);
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "n", null, try builtinExprT(a, "@sizeOf", try i32T(a), &.{}), false),
        try letStmt(a, "buf", null, catch_alloc, false),
        try exprStmt(a, try unsafeBlockExpr(a, unsafe_body)),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) }});
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0701 [*]u8 as *mut T cast outside unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alloc_call = try builtinExpr(a, "@alloc", &.{try ident(a, "n")});
    const catch_alloc = try catchExpr(a, alloc_call, "e", try blockExpr(a, try mkBlock(a, &.{try returnStmt(a, null)}, null)));
    const cast = try castExpr(a, try ident(a, "buf"), try rawPtrOf(a, try i32T(a), true));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "n", null, try builtinExprT(a, "@sizeOf", try i32T(a), &.{}), false),
        try letStmt(a, "buf", null, catch_alloc, false),
        try letStmt(a, "p", try rawPtrOf(a, try i32T(a), true), cast, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0701", 1);
}

test "positive: @sizeOf(T) in generic fn and generic fn returns !Channel<T>" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const channel = try structDeclEx(a, .class, "Channel", &.{
        fieldDecl(a, "handle", try named(a, "u64")),
        fieldDecl(a, "cap", try named(a, "usize")),
    }, &.{});
    channel.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const body = try mkBlock(a, &.{
        try letStmt(a, "n", null, try builtinExprT(a, "@sizeOf", try named(a, "T"), &.{}), false),
        try returnStmt(a, try structInitExpr(a, "Channel", &.{
            try fieldInit(a, "handle", try intLit(a, 0)),
            try fieldInit(a, "cap", try ident(a, "cap")),
        })),
    }, null);
    const channel_new = try genericFnDecl(a, "channel_new", &.{genericParam("T", &.{})}, &.{paramDecl("cap", try named(a, "usize"))}, try errOf(a, try namedArgs(a, "Channel", &.{try named(a, "T")})), body);
    const call = try callExprT(a, try ident(a, "channel_new"), &.{try i32T(a)}, &.{try intLit(a, 2)});
    const catch_call = try catchExpr(a, call, "e", try blockExpr(a, try mkBlock(a, &.{try returnStmt(a, null)}, null)));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "ch", null, catch_call, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{
            try castExpr(a, try fieldExpr(a, try ident(a, "ch"), "handle"), try named(a, "i64")),
        })),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = channel },
        .{ .fn_decl = channel_new },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, try errOf(a, try named(a, "void")), main_body) },
    });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Channel$i32"));
    try testing.expect(prog.fn_sigs.contains("channel_new$i32"));
    try testing.expectEqualStrings("channel_new$i32", prog.mangledCall(call).?);
    try testing.expectEqualStrings("Channel$i32", ctx.describe(prog.typeOf(catch_call)));
}


test "positive: generic aggregate method bodies see later-declared top-level symbols" {
    // Reproduces the cross-module ordering bug (RFC-0010 std/channel.z): the
    // first function's *signature* mentions Channel<i32>, which eager-cloned the
    // generic methods; their bodies reference externs/helpers/consts declared
    // later in the merged file. Body checking must be deferred until all
    // top-level declarations are collected.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zrt_send = try fnDeclEx(a, "zrt_chan_send", &.{paramDecl("handle", try named(a, "u64"))}, try i32T(a), null, .public, &.{}, &.{});
    zrt_send.is_extern = true;
    const class_decl = try structDeclEx(a, .class, "Channel", &.{fieldDecl(a, "handle", try named(a, "u64"))}, &.{
        try fnDeclEx(a, "send", &.{
            selfParam(try refOf(a, try namedArgs(a, "Channel", &.{try named(a, "T")}), false)),
            paramDecl("v", try i32T(a)),
        }, null, try mkBlock(a, &.{
            try letStmt(a, "code", null, try callExpr(a, try ident(a, "zrt_chan_send"), &.{try fieldExpr(a, try selfRef(a), "handle")}), false),
            try letStmt(a, "ok", null, try callExpr(a, try ident(a, "code_is"), &.{ try ident(a, "code"), try ident(a, "FLAG") }), false),
        }, null), .public, &.{}, &.{}),
    });
    class_decl.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const const_decl = try constDecl(a, "FLAG", try named(a, "u32"), try intLit(a, 5));
    const code_is = try fnDeclEx(a, "code_is", &.{
        paramDecl("code", try i32T(a)),
        paramDecl("want", try named(a, "u32")),
    }, try named(a, "bool"), try mkBlock(a, &.{
        try returnStmt(a, try binaryExpr(a, .eq, try castExpr(a, try ident(a, "code"), try named(a, "u32")), try ident(a, "want"))),
    }, null), .public, &.{}, &.{});
    const use_fn = try fnDeclEx(a, "use_channel", &.{paramDecl("ch", try refOf(a, try namedArgs(a, "Channel", &.{try i32T(a)}), false))}, null, try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try fieldExpr(a, try ident(a, "ch"), "send"), &.{try intLit(a, 1)})),
    }, null), .private, &.{}, &.{});
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = use_fn },
        .{ .struct_decl = class_decl },
        .{ .fn_decl = zrt_send },
        .{ .const_decl = const_decl },
        .{ .fn_decl = code_is },
    });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.fn_sigs.contains("Channel$i32.send"));
}

test "positive: `let _ = ...` discards and may repeat" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const side = try fnDecl(a, "side", &.{paramDecl("x", try i32T(a))}, try i32T(a), try mkBlock(a, &.{try returnStmt(a, try ident(a, "x"))}, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "_", null, try callExpr(a, try ident(a, "side"), &.{try intLit(a, 1)}), false),
        try letStmt(a, "_", null, try callExpr(a, try ident(a, "side"), &.{try intLit(a, 2)}), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = side },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "borrow liveness: nested borrow in a let initializer stays statement-scoped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b_decl = try structDeclEx(a, .class, "B", &.{fieldDecl(a, "value", try i32T(a))}, &.{});
    const take = try fnDecl(a, "take", &.{paramDecl("b", try refOf(a, try named(a, "B"), false))}, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try fieldExpr(a, try ident(a, "b"), "value")),
    }, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "b", null, try structInitExpr(a, "B", &.{try fieldInit(a, "value", try intLit(a, 1))}), true),
        try letStmt(a, "ok", null, try callExpr(a, try ident(a, "take"), &.{try unaryExpr(a, .addr_of, try ident(a, "b"))}), false),
        try assignStmt(a, try fieldExpr(a, try ident(a, "b"), "value"), try intLit(a, 2)),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "ok"), try named(a, "i64"))})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = b_decl },
        .{ .fn_decl = take },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "infer generic aggregate args through &Channel<T> parameters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const channel = try structDeclEx(a, .class, "Channel", &.{fieldDecl(a, "handle", try named(a, "u64"))}, &.{});
    channel.generics = try a.dupe(ast.GenericParam, &.{genericParam("T", &.{})});
    const sum2 = try genericFnDecl(a, "sum2", &.{genericParam("T", &.{})}, &.{
        paramDecl("x", try refOf(a, try namedArgs(a, "Channel", &.{try named(a, "T")}), false)),
        paramDecl("y", try refOf(a, try namedArgs(a, "Channel", &.{try named(a, "T")}), false)),
    }, try i32T(a), try mkBlock(a, &.{try returnStmt(a, try intLit(a, 0))}, null));
    const init_a = try structInitExpr(a, "Channel", &.{try fieldInit(a, "handle", try intLit(a, 1))});
    const init_b = try structInitExpr(a, "Channel", &.{try fieldInit(a, "handle", try intLit(a, 2))});
    const call = try callExpr(a, try ident(a, "sum2"), &.{
        try unaryExpr(a, .addr_of, try ident(a, "a")),
        try unaryExpr(a, .addr_of, try ident(a, "b")),
    });
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "a", try namedArgs(a, "Channel", &.{try i32T(a)}), init_a, false),
        try letStmt(a, "b", try namedArgs(a, "Channel", &.{try i32T(a)}), init_b, false),
        try letStmt(a, "s", null, call, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try ident(a, "s"), try named(a, "i64"))})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .struct_decl = channel },
        .{ .fn_decl = sum2 },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.fn_sigs.contains("sum2$i32"));
    try testing.expectEqualStrings("sum2$i32", prog.mangledCall(call).?);
}


test "positive: fn value <-> *mut u8 bridge casts inside unsafe (RFC-0011)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try fnDecl(a, "h", &.{paramDecl("x", try i32T(a))}, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try binaryExpr(a, .mul, try ident(a, "x"), try intLit(a, 2))),
    }, null));
    const ft = try funcTyRef(a, &.{try i32T(a)}, try i32T(a));
    const to_raw = try castExpr(a, try ident(a, "h"), try rawPtrOf(a, try named(a, "u8"), true));
    const back_to_fn = try castExpr(a, try ident(a, "p"), ft);
    const same_fn = try castExpr(a, try ident(a, "h"), ft);
    const unsafe_body = try mkBlock(a, &.{
        try letStmt(a, "p", try rawPtrOf(a, try named(a, "u8"), true), to_raw, false),
        try letStmt(a, "back", ft, back_to_fn, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{
            try castExpr(a, try callExpr(a, try ident(a, "back"), &.{try intLit(a, 21)}), try named(a, "i64")),
        })),
    }, null);
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "g", ft, same_fn, false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{
            try castExpr(a, try callExpr(a, try ident(a, "g"), &.{try intLit(a, 7)}), try named(a, "i64")),
        })),
        try exprStmt(a, try unsafeBlockExpr(a, unsafe_body)),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = h },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0701 fn value <-> *mut u8 cast outside unsafe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try fnDecl(a, "h", &.{paramDecl("x", try i32T(a))}, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const to_raw = try castExpr(a, try ident(a, "h"), try rawPtrOf(a, try named(a, "u8"), true));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "p", try rawPtrOf(a, try named(a, "u8"), true), to_raw, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = h },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0701", 1);
}

test "E0202 fn cast with a different signature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try fnDecl(a, "h", &.{paramDecl("x", try i32T(a))}, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const other_ft = try funcTyRef(a, &.{ try i32T(a), try i32T(a) }, try i32T(a));
    const bad = try castExpr(a, try ident(a, "h"), other_ft);
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "g", other_ft, bad, false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = h },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}


// ===========================================================================
// RFC-0011 function pointers / callbacks (HTTP handler foundations)
// ===========================================================================

test "positive: fn values as params, locals, class fields and extern callbacks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ft_i32 = try funcTyRef(a, &.{try i32T(a)}, try i32T(a));
    const double = try fnDecl(a, "double", &.{paramDecl("x", try i32T(a))}, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try binaryExpr(a, .mul, try ident(a, "x"), try intLit(a, 2))),
    }, null));
    const apply = try fnDecl(a, "apply", &.{ paramDecl("f", ft_i32), paramDecl("x", try i32T(a)) }, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try callExpr(a, try ident(a, "f"), &.{try ident(a, "x")})),
    }, null));

    const req_cls = try structDeclEx(a, .class, "Request", &.{fieldDecl(a, "id", try i32T(a))}, &.{});
    const res_cls = try structDeclEx(a, .class, "Response", &.{fieldDecl(a, "code", try i32T(a))}, &.{});
    const handler_ft = try funcTyRef(a, &.{
        try refOf(a, try named(a, "Request"), false),
        try refOf(a, try named(a, "Response"), true),
    }, null);
    const handle = try fnDecl(a, "handle", &.{
        paramDecl("req", try refOf(a, try named(a, "Request"), false)),
        paramDecl("res", try refOf(a, try named(a, "Response"), true)),
    }, null, try mkBlock(a, &.{
        try assignStmt(a, try fieldExpr(a, try ident(a, "res"), "code"), try intLit(a, 200)),
    }, null));
    const dispatch = try fnDecl(a, "dispatch", &.{
        selfParam(try refOf(a, try named(a, "Server"), false)),
        paramDecl("req", try refOf(a, try named(a, "Request"), false)),
        paramDecl("res", try refOf(a, try named(a, "Response"), true)),
    }, null, try mkBlock(a, &.{
        try exprStmt(a, try callExpr(a, try fieldExpr(a, try selfRef(a), "handler"), &.{ try ident(a, "req"), try ident(a, "res") })),
    }, null));
    const server_cls = try structDeclEx(a, .class, "Server", &.{fieldDecl(a, "handler", handler_ft)}, &.{dispatch});

    const cb_ft = try funcTyRef(a, &.{
        try named(a, "u64"),
        try named(a, "u64"),
        try rawPtrOf(a, try named(a, "u8"), true),
    }, try i32T(a));
    const register = try fnDeclEx(a, "register", &.{paramDecl("f", cb_ft)}, null, null, .public, &.{}, &.{});
    register.is_extern = true;
    const cb = try fnDecl(a, "cb", &.{
        paramDecl("a", try named(a, "u64")),
        paramDecl("b", try named(a, "u64")),
        paramDecl("p", try rawPtrOf(a, try named(a, "u8"), true)),
    }, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try castExpr(a, try binaryExpr(a, .add, try ident(a, "a"), try ident(a, "b")), try i32T(a))),
    }, null));

    const main_body = try mkBlock(a, &.{
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try callExpr(a, try ident(a, "apply"), &.{ try ident(a, "double"), try intLit(a, 21) }), try named(a, "i64"))})),
        try letStmt(a, "g", null, try ident(a, "double"), false),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try callExpr(a, try ident(a, "g"), &.{try intLit(a, 5)}), try named(a, "i64"))})),
        try letStmt(a, "srv", null, try structInitExpr(a, "Server", &.{try fieldInit(a, "handler", try ident(a, "handle"))}), true),
        try letStmt(a, "req", null, try structInitExpr(a, "Request", &.{try fieldInit(a, "id", try intLit(a, 1))}), false),
        try letStmt(a, "res", null, try structInitExpr(a, "Response", &.{try fieldInit(a, "code", try intLit(a, 0))}), true),
        try exprStmt(a, try callExpr(a, try fieldExpr(a, try ident(a, "srv"), "handler"), &.{ try unaryExpr(a, .addr_of, try ident(a, "req")), try unaryExpr(a, .addr_of_mut, try ident(a, "res")) })),
        try exprStmt(a, try callExpr(a, try ident(a, "register"), &.{try ident(a, "cb")})),
        try exprStmt(a, try builtinExpr(a, "@print_i", &.{try castExpr(a, try fieldExpr(a, try ident(a, "res"), "code"), try named(a, "i64"))})),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = double },
        .{ .fn_decl = apply },
        .{ .struct_decl = req_cls },
        .{ .struct_decl = res_cls },
        .{ .fn_decl = handle },
        .{ .struct_decl = server_cls },
        .{ .fn_decl = register },
        .{ .fn_decl = cb },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0500 generic function used as a callback value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_fn = try genericFnDecl(a, "id", &.{genericParam("T", &.{})}, &.{paramDecl("x", try named(a, "T"))}, try named(a, "T"), try mkBlock(a, &.{
        try returnStmt(a, try ident(a, "x")),
    }, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "g", null, try ident(a, "id"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = id_fn },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 1);
}

test "E0202 function value with a mismatched signature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const other = try fnDecl(a, "other", &.{ paramDecl("x", try i32T(a)), paramDecl("y", try i32T(a)) }, try i32T(a), try mkBlock(a, &.{
        try returnStmt(a, try binaryExpr(a, .add, try ident(a, "x"), try ident(a, "y"))),
    }, null));
    const ft_i32 = try funcTyRef(a, &.{try i32T(a)}, try i32T(a));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "g", ft_i32, try ident(a, "other"), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = other },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}


test "E0202 cannot bind a void value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try fnDecl(a, "v", &.{}, null, try mkBlock(a, &.{}, null));
    const main_body = try mkBlock(a, &.{
        try letStmt(a, "x", null, try callExpr(a, try ident(a, "v"), &.{}), false),
    }, null);
    var file = try mkFile(a, "main", &.{}, &.{
        .{ .fn_decl = v },
        .{ .fn_decl = try fnDecl(a, "main", &.{}, null, main_body) },
    });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}


// ===========================================================================
// RFC-0015 comptime value parameters (M2-19)
// ===========================================================================

test "positive: comptime value params on aggregate, method and generic fn" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\    len: usize
        \\
        \\    fn first(self: &Buf<T, N>) -> T {
        \\        return self.data[0];
        \\    }
        \\}
        \\
        \\fn keep<T, comptime N: usize>(b: Buf<T, N>) -> Buf<T, N> {
        \\    return b;
        \\}
        \\
        \\fn main() -> !void {
        \\    var b4 = Buf<i32, 4> { data: [4]i32{ 1, 2, 3, 4 }, len: 4 };
        \\    var b8 = Buf<i32, 8> { data: [8]i32{ 0, 0, 0, 0, 0, 0, 0, 0 }, len: 0 };
        \\    let k = keep<i32, 4>(b4);
        \\    let k2 = keep<i32, 4>(b4);
        \\    @print_i(k.first() as i64);
        \\    @print_i(k2.data[1] as i64);
        \\    @print_i(b8.len as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    if (diags.error_count != 0) {
        for (diags.items.items) |d| {
            std.debug.print("DBG {s} @ {d}:{d}\n", .{ d.code, d.span.line, d.span.col });
        }
    }
    try expectClean(&diags);
    try testing.expect(prog.aggregates.contains("Buf$i32$4"));
    try testing.expect(prog.aggregates.contains("Buf$i32$8"));
    try testing.expectEqualStrings("[4]i32", ctx.describe(prog.aggregates.get("Buf$i32$4").?.fields[0].ty));
    try testing.expectEqualStrings("[8]i32", ctx.describe(prog.aggregates.get("Buf$i32$8").?.fields[0].ty));
    try testing.expect(prog.fn_sigs.contains("keep$i32$4"));
    try testing.expect(prog.fn_sigs.contains("Buf$i32$4.first"));
    // Value args participate in dedupe: keep<i32,4> instantiated once.
    var keep4: usize = 0;
    var buf4: usize = 0;
    for (prog.instantiations.items) |inst| {
        if (std.mem.eql(u8, inst.mangled, "keep$i32$4")) keep4 += 1;
        if (std.mem.eql(u8, inst.mangled, "Buf$i32$4")) buf4 += 1;
    }
    try testing.expectEqual(@as(usize, 1), keep4);
    try testing.expectEqual(@as(usize, 1), buf4);
    // Representation: type_args carries TypeIds only; type_names keeps the full
    // generic order (type + value) so mangling/diagnostics stay aligned.
    for (prog.instantiations.items) |inst| {
        if (std.mem.eql(u8, inst.mangled, "Buf$i32$4")) {
            try testing.expectEqual(@as(usize, 1), inst.type_args.len);
            try testing.expectEqual(@as(usize, 2), inst.type_names.len);
            try testing.expectEqualStrings("4", inst.type_names[1]);
        }
    }
}

test "E0202 value/type generic argument kind mismatch (aggregate)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\fn f(x: Buf<4, i32>) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const d1 = try runChecked(&arena, &file);
    try expectCodeCount(&d1, "E0202", 2);
}

test "E0202 type argument given to a comptime parameter" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\fn f(x: Buf<i32, str>) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const d2 = try runChecked(&arena, &file);
    try expectCodeCount(&d2, "E0202", 1);
}

test "E0500 comptime generic argument count mismatch and non-usize declaration" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\struct Bad<comptime N: i32> {
        \\    v: [N]i32
        \\}
        \\
        \\fn f(x: Buf<i32>) -> void {
        \\}
        \\
        \\fn g(x: Bad<4>) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const d3 = try runChecked(&arena, &file);
    try expectCodeCount(&d3, "E0500", 2);
}

test "E0201 unknown comptime parameter in array length" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn f(x: [M]i32) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const d4 = try runChecked(&arena, &file);
    try expectCodeCount(&d4, "E0201", 1);
}

test "E0500 comptime value parameter requires explicit generic args" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\}
        \\
        \\fn keep<T, comptime N: usize>(b: Buf<T, N>) -> Buf<T, N> {
        \\    return b;
        \\}
        \\
        \\fn main() -> !void {
        \\    var b4 = Buf<i32, 4> { data: [4]i32{ 1, 2, 3, 4 } };
        \\    let k = keep(b4);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const d5 = try runChecked(&arena, &file);
    try expectCodeCount(&d5, "E0500", 1);
}


test "positive: comptime value params on a generic enum" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\enum Flags<comptime N: usize> {
        \\    none
        \\    some
        \\}
        \\
        \\fn use_flags<comptime N: usize>(f: Flags<N>) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    let a: Flags<4> = .none;
        \\    let b: Flags<8> = .some;
        \\    use_flags<4>(a);
        \\    use_flags<8>(b);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.enums.contains("Flags$4"));
    try testing.expect(prog.enums.contains("Flags$8"));
}


test "E0202 integer literal in a type position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lit_ty = try makeType(a, .{ .int_lit = 4 });
    const f = try fnDecl(a, "f", &.{paramDecl("x", lit_ty)}, null, try mkBlock(a, &.{}, null));
    var file = try mkFile(a, "main", &.{}, &.{.{ .fn_decl = f }});
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}


test "positive: unannotated integer inference ladder (i32/i64/u64)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn take_i32(v: i32) -> i32 {
        \\    return v;
        \\}
        \\
        \\fn take_i64(v: i64) -> i64 {
        \\    return v;
        \\}
        \\
        \\fn take_u64(v: u64) -> u64 {
        \\    return v;
        \\}
        \\
        \\fn main() -> !void {
        \\    let small = 42;
        \\    let mid = 5000000000;
        \\    let top = 18446744073709551615;
        \\    let neg_small = -5;
        \\    let neg_mid = -3000000000;
        \\    take_i32(small);
        \\    take_i32(neg_small);
        \\    take_i64(mid);
        \\    take_i64(neg_mid);
        \\    take_u64(top);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0202 inferred i64 does not flow into an i32 parameter" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn take_i32(v: i32) -> i32 {
        \\    return v;
        \\}
        \\
        \\fn main() -> !void {
        \\    let mid = 5000000000;
        \\    take_i32(mid);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0202 unannotated integer inference overflow" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let too = 18446744073709551616;
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "does not fit in any inferred type");
}

test "positive: unannotated module const inference ladder (i32/i64/u64)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn take_i32(v: i32) -> i32 {
        \\    return v;
        \\}
        \\
        \\fn take_i64(v: i64) -> i64 {
        \\    return v;
        \\}
        \\
        \\fn take_u64(v: u64) -> u64 {
        \\    return v;
        \\}
        \\
        \\const SMALL = 42;
        \\const MID = 5000000000;
        \\const NEG = -3000000000;
        \\const TOP = 18446744073709551615;
        \\const I32_MAX = 2147483647;
        \\const OVER_I32 = 2147483648;
        \\const TYPED: i64 = 5;
        \\
        \\fn main() -> !void {
        \\    take_i32(SMALL);
        \\    take_i32(I32_MAX);
        \\    take_i64(MID);
        \\    take_i64(NEG);
        \\    take_i64(OVER_I32);
        \\    take_u64(TOP);
        \\    take_i64(TYPED);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    // The ladder: smallest type that holds the value, exactly like `let`.
    try testing.expectEqualStrings("i32", ctx.describe(prog.consts.get("SMALL").?.ty));
    try testing.expectEqualStrings("i64", ctx.describe(prog.consts.get("MID").?.ty));
    try testing.expectEqualStrings("i64", ctx.describe(prog.consts.get("NEG").?.ty));
    try testing.expectEqualStrings("u64", ctx.describe(prog.consts.get("TOP").?.ty));
    // Ladder boundary: the i32 max stays i32, one more falls to i64.
    try testing.expectEqualStrings("i32", ctx.describe(prog.consts.get("I32_MAX").?.ty));
    try testing.expectEqualStrings("i64", ctx.describe(prog.consts.get("OVER_I32").?.ty));
    // An annotated const keeps its annotation.
    try testing.expectEqualStrings("i64", ctx.describe(prog.consts.get("TYPED").?.ty));
}

test "E0202 unannotated module const inference overflow" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const TOO = 99999999999999999999;
        \\const NEG_TOO = -99999999999999999999;
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 2);
    try expectDiagContains(&diags, "E0202", "annotate const 'TOO' explicitly");
    try expectDiagContains(&diags, "E0202", "annotate const 'NEG_TOO' explicitly");
}

test "E0202 inferred i64 const does not flow into an i32 parameter" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const MID = 5000000000;
        \\
        \\fn take_i32(v: i32) -> i32 {
        \\    return v;
        \\}
        \\
        \\fn main() -> !void {
        \\    take_i32(MID);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    // One precise E0202 (the value diagnostic); no duplicate "expected i32" line.
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "does not fit in type 'i32'");
}


// ===========================================================================
// RFC-0019 generic interfaces / impls / dyn instances (M2-25)
// ===========================================================================

test "positive: generic interface with two impls and dyn instances" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Container<T> {
        \\    fn get(self: &Self) -> T;
        \\    fn put(self: &mut Self, v: T) -> void;
        \\}
        \\
        \\struct Box<T> {
        \\    value: T
        \\}
        \\
        \\impl Container<i32> for Box<i32> {
        \\    fn get(self: &Box<i32>) -> i32 {
        \\        return self.value;
        \\    }
        \\    fn put(self: &mut Box<i32>, v: i32) -> void {
        \\        self.value = v;
        \\    }
        \\}
        \\
        \\impl Container<str> for Box<str> {
        \\    fn get(self: &Box<str>) -> str {
        \\        return self.value;
        \\    }
        \\    fn put(self: &mut Box<str>, v: str) -> void {
        \\        self.value = v;
        \\    }
        \\}
        \\
        \\fn use_i32(c: dyn Container<i32>) -> i32 {
        \\    return c.get();
        \\}
        \\
        \\fn use_str(c: dyn Container<str>) -> str {
        \\    return c.get();
        \\}
        \\
        \\fn main() -> !void {
        \\    var b = Box<i32> { value: 7 };
        \\    let d: dyn Container<i32> = &b;
        \\    @print_i(use_i32(d) as i64);
        \\    @print_i(use_i32(&b) as i64);
        \\    var s = Box<str> { value: "hi" };
        \\    let ds: dyn Container<str> = &s;
        \\    @println(use_str(ds));
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expect(prog.interfaces.contains("Container$i32"));
    try testing.expect(prog.interfaces.contains("Container$str"));
    try testing.expect(prog.dyn_interfaces.contains("Container$i32"));
    try testing.expect(prog.dyn_interfaces.contains("Container$str"));
    // Method order is interface declaration order, T substituted, Self preserved.
    const ci = prog.interfaces.get("Container$i32").?;
    try testing.expectEqual(@as(usize, 2), ci.method_names.len);
    try testing.expectEqualStrings("get", ci.method_names[0]);
    try testing.expectEqualStrings("put", ci.method_names[1]);
    const get_m = ci.methods.get("get").?;
    try testing.expectEqualStrings("i32", get_m.ret.?.named.name);
    // Two impls registered under instance names.
    try testing.expect(prog.implements("Container$i32", "Box$i32"));
    try testing.expect(prog.implements("Container$str", "Box$str"));
    try testing.expectEqual(@as(usize, 2), prog.impls.items.len);
    try testing.expect(prog.fn_sigs.contains("Box$i32.get"));
    try testing.expect(prog.fn_sigs.contains("Box$str.put"));
}

test "E0500/E0202 generic interface and impl argument errors" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Container<T> {
        \\    fn get(self: &Self) -> T;
        \\}
        \\
        \\struct Box<T> {
        \\    value: T
        \\}
        \\
        \\fn arity(c: dyn Container<i32, str>) -> void {
        \\}
        \\
        \\fn kind(c: dyn Container<4>) -> void {
        \\}
        \\
        \\impl Container<i32> for Box<i32, i32> {
        \\    fn get(self: &Box<i32>) -> i32 {
        \\        return 1;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0500", 2); // interface arity + target arity
    try expectCodeCount(&diags, "E0202", 1); // value arg for type parameter
}

test "E0202 generic impl missing method and signature mismatch" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Container<T> {
        \\    fn get(self: &Self) -> T;
        \\    fn put(self: &mut Self, v: T) -> void;
        \\}
        \\
        \\struct Box<T> {
        \\    value: T
        \\}
        \\
        \\impl Container<i32> for Box<i32> {
        \\    fn get(self: &Box<i32>) -> i32 {
        \\        return self.value;
        \\    }
        \\}
        \\
        \\impl Container<str> for Box<str> {
        \\    fn get(self: &Box<str>) -> str {
        \\        return self.value;
        \\    }
        \\    fn put(self: &mut Box<str>, v: str) -> i32 {
        \\        return 1;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 2); // missing put + signature mismatch
}

test "E0704 duplicate generic impl and E0705 dyn without impl" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Container<T> {
        \\    fn get(self: &Self) -> T;
        \\}
        \\
        \\struct Box<T> {
        \\    value: T
        \\}
        \\
        \\struct Other {
        \\    v: i32
        \\}
        \\
        \\impl Container<i32> for Box<i32> {
        \\    fn get(self: &Box<i32>) -> i32 {
        \\        return self.value;
        \\    }
        \\}
        \\
        \\impl Container<i32> for Box<i32> {
        \\    fn get(self: &Box<i32>) -> i32 {
        \\        return self.value;
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let o = Other { v: 1 };
        \\    let d: dyn Container<i32> = &o;
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0704", 1);
    try expectCodeCount(&diags, "E0705", 1);
}

test "E0706 generic interface with Self outside receiver cannot be dyn" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Bad<T> {
        \\    fn merge(self: &Self, other: &Self) -> T;
        \\}
        \\
        \\fn use_bad(b: dyn Bad<i32>) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0706", 1);
}


// ===========================================================================
// M3-2: implicit raw-pointer conversions (§4.1.4) + Send/Sync (E0702)
// ===========================================================================

test "positive: implicit &T->*T, &mut T->*mut T, *mut T->*T (unsafe)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn shared_to_raw(x: &i32) -> *i32 {
        \\    return unsafe { x };
        \\}
        \\
        \\fn mut_to_raw(x: &mut i32) -> *mut i32 {
        \\    return unsafe { x };
        \\}
        \\
        \\fn raw_to_shared(p: *mut i32) -> *i32 {
        \\    return p;
        \\}
        \\
        \\fn read_and_write(x: &mut i32) -> i32 {
        \\    let p: *mut i32 = unsafe { x };
        \\    unsafe { *p = 5; }
        \\    let ro: *i32 = p;
        \\    return unsafe { *ro };
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0701 implicit reference-to-raw conversion outside unsafe" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn bad(x: &i32) -> *i32 {
        \\    return x;
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0701", 1);
}

test "E0202 implicit &T->*mut T is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn bad(x: &i32) -> *mut i32 {
        \\    return unsafe { x };
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0202 implicit *T->*mut T and *T->&T are rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn widen(p: *i32) -> *mut i32 {
        \\    return p;
        \\}
        \\
        \\fn to_ref(p: *i32) -> &i32 {
        \\    return unsafe { p };
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 2);
}

test "E0202 write through read-only *T" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn bad(p: *i32) -> void {
        \\    unsafe { *p = 1; }
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
    try expectDiagContains(&diags, "E0202", "read-only");
}

test "positive Send: immutable references and all-Send aggregates" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Payload {
        \\    a: i32
        \\    b: u64
        \\}
        \\
        \\fn worker(n: i32, p: &Payload, q: u64) -> void {
        \\}
        \\
        \\fn worker_by_value(p: Payload) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Payload { a: 1, b: 2 };
        \\    scope {
        \\        spawn worker(3, &p, 4);
        \\        spawn worker_by_value(p);
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0702 spawn with &mut T is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn worker(x: &mut i32) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    var a: i32 = 0;
        \\    scope {
        \\        spawn worker(&mut a);
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
    try expectDiagContains(&diags, "E0702", "&mut");
}

test "E0702 spawn with a raw pointer is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\#![unsafe]
        \\
        \\module main;
        \\
        \\fn worker(p: *mut i32) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    var a: i32 = 0;
        \\    let p: *mut i32 = &mut a;
        \\    scope {
        \\        spawn worker(p);
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
    try expectDiagContains(&diags, "E0702", "raw pointer");
}

test "E0702 spawn with a class value is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\class Conn {
        \\    fd: i32
        \\}
        \\
        \\fn worker(c: Conn) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    let c = Conn { fd: 1 };
        \\    scope {
        \\        spawn worker(c);
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
    try expectDiagContains(&diags, "E0702", "class");
}

test "E0702 detach with &mut T is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn worker(x: &mut i32) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    var a: i32 = 0;
        \\    detach worker(&mut a);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
}

test "positive Send: Channel handle by value and shared Channel reference" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\class Channel<T> {
        \\    handle: u64
        \\    cap: usize
        \\
        \\    fn dup(self: &Channel<T>) -> Channel<T> {
        \\        return Channel<T> { handle: self.handle, cap: self.cap };
        \\    }
        \\}
        \\
        \\fn producer(ch: Channel<i32>) -> void {
        \\}
        \\
        \\fn shared_ref(ch: &Channel<i32>) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    let ch = Channel<i32> { handle: 1, cap: 2 };
        \\    scope {
        \\        spawn producer(ch.dup());
        \\        spawn shared_ref(&ch);
        \\    }
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}


// ===========================================================================
// M3-3: generic interface constraints (§5.2 / E0501)
// ===========================================================================

test "positive: T: Shape constraint satisfied (generic fn)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> i32;
        \\}
        \\
        \\struct Point {
        \\    x: i32
        \\}
        \\
        \\impl Shape for Point {
        \\    fn area(self: &Point) -> i32 {
        \\        return self.x;
        \\    }
        \\}
        \\
        \\fn total<T: Shape>(x: T) -> i32 {
        \\    return x.area();
        \\}
        \\
        \\fn main() -> !void {
        \\    let p = Point { x: 3 };
        \\    @print_i(total(p) as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0501 interface constraint not implemented by the type" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> i32;
        \\}
        \\
        \\struct No {
        \\    v: i32
        \\}
        \\
        \\fn total<T: Shape>(x: T) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    total(No { v: 1 });
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
    try expectDiagContains(&diags, "E0501", "No");
    try expectDiagContains(&diags, "E0501", "Shape");
    try expectDiagContains(&diags, "E0501", "area");
}

test "E0501 multi constraints report only the missing interface" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface A {
        \\    fn a(self: &Self) -> void;
        \\}
        \\
        \\interface B {
        \\    fn b(self: &Self) -> void;
        \\}
        \\
        \\struct Both {
        \\    v: i32
        \\}
        \\
        \\impl A for Both {
        \\    fn a(self: &Both) -> void {
        \\    }
        \\}
        \\
        \\fn need_ab<T: A + B>(x: T) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    need_ab(Both { v: 1 });
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
    try expectDiagContains(&diags, "E0501", "'B'");
    try expectDiagContains(&diags, "E0501", "b");
}

test "E0501 multi constraints report all missing interfaces" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface A {
        \\    fn a(self: &Self) -> void;
        \\}
        \\
        \\interface B {
        \\    fn b(self: &Self) -> void;
        \\}
        \\
        \\struct None {
        \\    v: i32
        \\}
        \\
        \\fn need_ab<T: A + B>(x: T) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    need_ab(None { v: 1 });
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 2);
}

test "positive: multi constraints satisfied" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface A {
        \\    fn a(self: &Self) -> void;
        \\}
        \\
        \\interface B {
        \\    fn b(self: &Self) -> void;
        \\}
        \\
        \\struct Both {
        \\    v: i32
        \\}
        \\
        \\impl A for Both {
        \\    fn a(self: &Both) -> void {
        \\    }
        \\}
        \\
        \\impl B for Both {
        \\    fn b(self: &Both) -> void {
        \\    }
        \\}
        \\
        \\fn need_ab<T: A + B>(x: T) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    need_ab(Both { v: 1 });
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0501 generic aggregate type constraint" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> i32;
        \\}
        \\
        \\struct Bad {
        \\    v: i32
        \\}
        \\
        \\struct Holder<T: Shape> {
        \\    value: T
        \\}
        \\
        \\fn main() -> !void {
        \\    let h: Holder<Bad> = Holder { value: Bad { v: 1 } };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
    try expectDiagContains(&diags, "E0501", "Holder");
}

test "E0501 interface constraint signature mismatch" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> i32;
        \\}
        \\
        \\struct Bad {
        \\    v: i32
        \\}
        \\
        \\impl Shape for Bad {
        \\    fn area(self: &Bad) -> i64 {
        \\        return 1;
        \\    }
        \\}
        \\
        \\fn total<T: Shape>(x: T) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    total(Bad { v: 1 });
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
    try expectDiagContains(&diags, "E0501", "signature mismatch");
}

test "positive: unconstrained generic function is unaffected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct No {
        \\    v: i32
        \\}
        \\
        \\fn anything<T>(x: T) -> void {
        \\}
        \\
        \\fn main() -> !void {
        \\    anything(No { v: 1 });
        \\    anything(3);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0501 generic method constraint" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\interface Shape {
        \\    fn area(self: &Self) -> i32;
        \\}
        \\
        \\struct No {
        \\    v: i32
        \\}
        \\
        \\struct Box {
        \\    h: i32
        \\
        \\    fn apply<T: Shape>(self: &Box, x: T) -> void {
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    let b = Box { h: 1 };
        \\    b.apply(No { v: 1 });
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0501", 1);
    try expectDiagContains(&diags, "E0501", "Shape");
}


// ===========================================================================
// M3-11 / RFC-0003: concrete error set payloads
// ===========================================================================

test "positive: construct/match/propagate error payload" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error FileError {
        \\    not_found: i32
        \\    denied
        \\}
        \\
        \\fn inner() -> FileError!i32 {
        \\    return error.not_found(7);
        \\}
        \\
        \\fn outer() -> FileError!i32 {
        \\    return try inner();
        \\}
        \\
        \\fn main() -> !void {
        \\    let v = outer() catch |err| {
        \\        match err {
        \\            .not_found(code) => {
        \\                @print_i((code + 1) as i64);
        \\                return;
        \\            }
        \\            .denied => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\    @print_i(v as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: payload can be discarded in match" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    has: i32
        \\    none
        \\}
        \\
        \\fn f() -> E!void {
        \\    return error.has(1);
        \\}
        \\
        \\fn main() -> !void {
        \\    f() catch |err| {
        \\        match err {
        \\            .has => {
        \\                return;
        \\            }
        \\            .none => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0606 payload variant requires an argument" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    has: i32
        \\}
        \\
        \\fn f() -> E!void {
        \\    return error.has;
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
}

test "E0606 no-payload variant rejects an argument" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    plain
        \\}
        \\
        \\fn f() -> E!void {
        \\    return error.plain(1);
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
}

test "E0606 payload type mismatch and wrong argument count" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    has: i32
        \\}
        \\
        \\fn bad_type() -> E!void {
        \\    return error.has("wrong");
        \\}
        \\
        \\fn bad_count() -> E!void {
        \\    return error.has(1, 2);
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 2);
    try expectDiagContains(&diags, "E0606", "expects type");
}

test "E0606 no-payload variant cannot bind a payload in match" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    has: i32
        \\    plain
        \\}
        \\
        \\fn f() -> E!void {
        \\    return error.plain;
        \\}
        \\
        \\fn main() -> !void {
        \\    f() catch |err| {
        \\        match err {
        \\            .has(v) => {
        \\                return;
        \\            }
        \\            .plain(v) => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "no payload");
}

test "E0606 unsupported error payload type (aggregate > 16 bytes)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Big {
        \\    a: i64
        \\    b: i64
        \\    c: i64
        \\}
        \\
        \\error Bad {
        \\    detail: Big
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "not supported");
}


test "positive: str error payload construct and match binding (M3-12)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error FileError {
        \\    text: str
        \\    other
        \\}
        \\
        \\fn fail() -> FileError!void {
        \\    return error.text("hello");
        \\}
        \\
        \\fn main() -> !void {
        \\    fail() catch |err| {
        \\        match err {
        \\            .text(s) => {
        \\                @println(s);
        \\                return;
        \\            }
        \\            .other => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: void payload return in Set!void and inferred !void functions" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error FileError {
        \\    text: str
        \\    other
        \\}
        \\
        \\fn concrete() -> FileError!void {
        \\    return error.text("concrete");
        \\}
        \\
        \\fn inferred() -> !void {
        \\    return error.text("inferred");
        \\}
        \\
        \\fn main() -> !void {
        \\    concrete() catch |err| {
        \\        match err {
        \\            .text(s) => {
        \\                @println(s);
        \\                return;
        \\            }
        \\            .other => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\    inferred() catch |err| {
        \\        match err {
        \\            .text(s) => {
        \\                @println(s);
        \\                return;
        \\            }
        \\            else => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: void try propagation keeps payload types" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    text: str
        \\    code: i32
        \\}
        \\
        \\fn inner() -> E!void {
        \\    return error.text("x");
        \\}
        \\
        \\fn outer() -> E!void {
        \\    try inner();
        \\    return error.code(5);
        \\}
        \\
        \\fn main() -> !void {
        \\    outer() catch |err| {
        \\        match err {
        \\            .text(s) => {
        \\                @println(s);
        \\                return;
        \\            }
        \\            .code(c) => {
        \\                @print_i(c as i64);
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0606 void fallible try subset mismatch still reported" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error A {
        \\    a_err: i32
        \\}
        \\
        \\error B {
        \\    b_err: i32
        \\}
        \\
        \\fn fa() -> A!void {
        \\    return error.a_err(1);
        \\}
        \\
        \\fn fb() -> B!void {
        \\    try fa();
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
}

test "E0606 str payload type mismatch" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    text: str
        \\}
        \\
        \\fn f() -> E!void {
        \\    return error.text(1);
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "expects type 'str'");
}


// ===========================================================================
// RFC-0004 M3-15: comptime blocks
// ===========================================================================

test "positive: comptime arithmetic/let with usize expected type" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const N: usize = comptime {
        \\    let a = 3;
        \\    let b = 4;
        \\    a * a + b * b
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(N as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "N")) {
            value_expr = cd.value;
        },
        else => {},
    };
    const cv = prog.comptime_values.get(value_expr.?).?;
    try testing.expect(!cv.is_bool);
    try testing.expectEqual(@as(i128, 25), cv.int_value);
    try testing.expectEqualStrings("u64", ctx.describe(prog.typeOf(value_expr.?)));
    try testing.expectEqualStrings("u64", ctx.describe(prog.consts.get("N").?.ty));
}

test "positive: comptime bool result" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const OK: bool = comptime {
        \\    (1 < 2) and (3 == 3)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_b(OK);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "OK")) {
            value_expr = cd.value;
        },
        else => {},
    };
    const cv = prog.comptime_values.get(value_expr.?).?;
    try testing.expect(cv.is_bool);
    try testing.expect(cv.bool_value);
    try testing.expectEqualStrings("bool", ctx.describe(prog.typeOf(value_expr.?)));
}

test "positive: comptime if expression and expected i32" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let x: i32 = comptime {
        \\        let a = 2;
        \\        if (a > 1) {
        \\            a * 10
        \\        } else {
        \\            0
        \\        }
        \\    };
        \\    @print_i(x as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var main_decl: ?*const ast.FnDecl = null;
    for (file.items) |item| switch (item) {
        .fn_decl => |fd| if (std.mem.eql(u8, fd.name, "main")) {
            main_decl = fd;
        },
        else => {},
    };
    const init = main_decl.?.body.?.stmts[0].let_decl.init.?;
    const cv = prog.comptime_values.get(init).?;
    try testing.expectEqual(@as(i128, 20), cv.int_value);
    try testing.expectEqualStrings("i32", ctx.describe(prog.typeOf(init)));
}

test "positive: comptime while with mutable local" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let n: i64 = comptime {
        \\        var i: i64 = 0;
        \\        var sum: i64 = 0;
        \\        while (i < 3) {
        \\            sum = sum + i;
        \\            i = i + 1;
        \\        }
        \\        sum
        \\    };
        \\    @print_i(n);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var main_decl: ?*const ast.FnDecl = null;
    for (file.items) |item| switch (item) {
        .fn_decl => |fd| if (std.mem.eql(u8, fd.name, "main")) {
            main_decl = fd;
        },
        else => {},
    };
    const init = main_decl.?.body.?.stmts[0].let_decl.init.?;
    try testing.expectEqual(@as(i128, 3), prog.comptime_values.get(init).?.int_value);
    try testing.expectEqualStrings("i64", ctx.describe(prog.typeOf(init)));
}

test "E0511 comptime step budget exceeded" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let n: i64 = comptime {
        \\        var i: i64 = 0;
        \\        while (true) {
        \\            i = i + 1;
        \\        }
        \\        i
        \\    };
        \\    @print_i(n);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0511", 1);
}

test "E0512 unsupported comptime expression" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let n: i32 = comptime {
        \\        "text"
        \\    };
        \\    @print_i(n as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}

test "E0202 comptime integer in float context" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let f: f64 = comptime {
        \\        1 + 2
        \\    };
        \\    @print_f(f);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}


// ===========================================================================
// M3-19: comptime outer consts + f64/char error payloads
// ===========================================================================

test "positive: comptime block references outer int const" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const BASE: i32 = 10;
        \\
        \\const N: usize = comptime {
        \\    BASE + 5
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(N as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "N")) {
            value_expr = cd.value;
        },
        else => {},
    };
    try testing.expectEqual(@as(i128, 15), prog.comptime_values.get(value_expr.?).?.int_value);
}

test "positive: comptime block references outer bool const" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const FLAG: bool = true;
        \\
        \\const OK: bool = comptime {
        \\    FLAG and (1 < 2)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_b(OK);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "OK")) {
            value_expr = cd.value;
        },
        else => {},
    };
    try testing.expect(prog.comptime_values.get(value_expr.?).?.bool_value);
}

test "E0512 comptime block cannot reference a function parameter" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn f(param: i32) -> i32 {
        \\    let x: i32 = comptime {
        \\        param + 1
        \\    };
        \\    return x;
        \\}
        \\
        \\fn main() -> !void {
        \\    @print_i(f(1) as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
    try expectDiagContains(&diags, "E0512", "parameter");
}

test "E0512 comptime block cannot reference a runtime let" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let a = 3;
        \\    let b: i32 = comptime {
        \\        a + 1
        \\    };
        \\    @print_i(b as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}

test "E0512 comptime block undefined identifier and forward const" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const A: usize = comptime {
        \\    B + 1
        \\};
        \\
        \\const B: usize = 2;
        \\
        \\fn main() -> !void {
        \\    let x: i32 = comptime {
        \\        missing + 1
        \\    };
        \\    @print_i(x as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 2);
}

test "positive: f64 error payload construct and match binding" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error MathError {
        \\    ratio: f64
        \\    other
        \\}
        \\
        \\fn fail() -> MathError!void {
        \\    return error.ratio(1.5);
        \\}
        \\
        \\fn main() -> !void {
        \\    fail() catch |err| {
        \\        match err {
        \\            .ratio(r) => {
        \\                @print_f(r);
        \\                return;
        \\            }
        \\            .other => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: char error payload construct and match binding" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error ParseError {
        \\    bad: char
        \\    other
        \\}
        \\
        \\fn fail() -> ParseError!void {
        \\    return error.bad('x');
        \\}
        \\
        \\fn main() -> !void {
        \\    fail() catch |err| {
        \\        match err {
        \\            .bad(c) => {
        \\                @print_ch(c);
        \\                return;
        \\            }
        \\            .other => {
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}


// ===========================================================================
// M3-20: comptime pure scalar function calls
// ===========================================================================

test "positive: comptime recursive factorial" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn fact(n: i32) -> i32 {
        \\    if (n <= 1) {
        \\        return 1;
        \\    }
        \\    return n * fact(n - 1);
        \\}
        \\
        \\const F: i32 = comptime {
        \\    fact(5)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(F as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "F")) {
            value_expr = cd.value;
        },
        else => {},
    };
    try testing.expectEqual(@as(i128, 120), prog.comptime_values.get(value_expr.?).?.int_value);
}

test "positive: comptime recursive fibonacci" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn fib(n: i32) -> i32 {
        \\    if (n < 2) {
        \\        return n;
        \\    }
        \\    return fib(n - 1) + fib(n - 2);
        \\}
        \\
        \\const V: i32 = comptime {
        \\    fib(10)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(V as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "V")) {
            value_expr = cd.value;
        },
        else => {},
    };
    try testing.expectEqual(@as(i128, 55), prog.comptime_values.get(value_expr.?).?.int_value);
}

test "positive: comptime nested function calls" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b;
        \\}
        \\
        \\fn twice(x: i32) -> i32 {
        \\    return add(x, x);
        \\}
        \\
        \\const T: i32 = comptime {
        \\    twice(add(1, 2))
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(T as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "T")) {
            value_expr = cd.value;
        },
        else => {},
    };
    try testing.expectEqual(@as(i128, 6), prog.comptime_values.get(value_expr.?).?.int_value);
}

test "E0512 comptime function argument type mismatch" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b;
        \\}
        \\
        \\fn main() -> !void {
        \\    let x: i32 = comptime {
        \\        add(1, true)
        \\    };
        \\    @print_i(x as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}

test "E0512 comptime call to non-pure function" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn impure() -> i32 {
        \\    @print_i(1);
        \\    return 1;
        \\}
        \\
        \\const X: i32 = comptime {
        \\    impure()
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(X as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}

test "E0512 comptime call depth exceeded" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn deep(n: i32) -> i32 {
        \\    return deep(n + 1);
        \\}
        \\
        \\const D: i32 = comptime {
        \\    deep(0)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(D as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
    try expectDiagContains(&diags, "E0512", "depth");
}

test "E0511 comptime budget shared across function calls" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn spin() -> i32 {
        \\    var i: i32 = 0;
        \\    while (i < 200000) {
        \\        i = i + 1;
        \\    }
        \\    return i;
        \\}
        \\
        \\const S: i32 = comptime {
        \\    spin()
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(S as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0511", 1);
}


// ===========================================================================
// M3-22: comptime integer arrays / lookup tables
// ===========================================================================

test "positive: const comptime array lookup table" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const TBL: [4]i32 = comptime {
        \\    [4]i32{1, 2, 3, 4}
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(TBL[0] as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var value_expr: ?*const ast.Expr = null;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| if (std.mem.eql(u8, cd.name, "TBL")) {
            value_expr = cd.value;
        },
        else => {},
    };
    const cv = prog.comptime_values.get(value_expr.?).?;
    const items = cv.array_items.?;
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqual(@as(i128, 1), items[0]);
    try testing.expectEqual(@as(i128, 4), items[3]);
    try testing.expectEqualStrings("[4]i32", ctx.describe(prog.typeOf(value_expr.?)));
}

test "positive: local comptime array let and index" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let a: [3]i32 = comptime {
        \\        [3]i32{10, 20, 30}
        \\    };
        \\    @print_i(a[1] as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: comptime index into array local and literal" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const V: i32 = comptime {
        \\    [2]i32{7, 8}[1]
        \\};
        \\
        \\const W: i32 = comptime {
        \\    let a = [3]i32{10, 20, 30};
        \\    a[2]
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(V as i64);
        \\    @print_i(W as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    for (file.items) |item| {
        switch (item) {
            .const_decl => |cd| {
                const cv = prog.comptime_values.get(cd.value).?;
                if (std.mem.eql(u8, cd.name, "V")) try testing.expectEqual(@as(i128, 8), cv.int_value);
                if (std.mem.eql(u8, cd.name, "W")) try testing.expectEqual(@as(i128, 30), cv.int_value);
            },
            else => {},
        }
    }
}

test "E0202 comptime array length mismatch" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const BAD: [2]i32 = comptime {
        \\    [3]i32{1, 2, 3}
        \\};
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0202", 1);
}

test "E0512 comptime array non-integer element" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const BAD: [2]i32 = comptime {
        \\    [2]i32{1, true}
        \\};
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}

test "E0512 comptime array index out of bounds" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const V: i32 = comptime {
        \\    [2]i32{7, 8}[5]
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(V as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}

test "E0512 comptime array result requires expected array type" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn main() -> !void {
        \\    let a = comptime {
        \\        [2]i32{1, 2}
        \\    };
        \\    @print_i(a[0] as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
}


// ===========================================================================
// M3-28: aggregate error payloads (flat scalar aggregates <= 16 bytes)
// ===========================================================================

test "positive: two-field struct error payload construct and match fields" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Meta {
        \\    kind: i32
        \\    code: u32
        \\}
        \\
        \\error E {
        \\    meta: Meta
        \\}
        \\
        \\fn fail() -> E!void {
        \\    return error.meta(Meta { kind: 1, code: 2 });
        \\}
        \\
        \\fn main() -> !void {
        \\    fail() catch |err| {
        \\        match err {
        \\            .meta(m) => {
        \\                @print_i(m.kind as i64);
        \\                @print_i(m.code as i64);
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: single-field struct error payload" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Point {
        \\    x: i32
        \\}
        \\
        \\error E {
        \\    p: Point
        \\}
        \\
        \\fn fail() -> E!void {
        \\    return error.p(Point { x: 7 });
        \\}
        \\
        \\fn main() -> !void {
        \\    fail() catch |err| {
        \\        match err {
        \\            .p(v) => {
        \\                @print_i(v.x as i64);
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: fixed array error payload [4]i32 (16 bytes)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\error E {
        \\    arr: [4]i32
        \\}
        \\
        \\fn fail() -> E!void {
        \\    return error.arr([4]i32{ 1, 2, 3, 4 });
        \\}
        \\
        \\fn main() -> !void {
        \\    fail() catch |err| {
        \\        match err {
        \\            .arr(a) => {
        \\                @print_i(a[2] as i64);
        \\                return;
        \\            }
        \\        }
        \\    };
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0606 aggregate payload with a pointer field is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct PtrBox {
        \\    p: *i32
        \\}
        \\
        \\error E {
        \\    box: PtrBox
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "flat scalar aggregate");
}

test "E0606 aggregate payload with a str field is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Named {
        \\    name: str
        \\    v: i32
        \\}
        \\
        \\error E {
        \\    named: Named
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
    try expectDiagContains(&diags, "E0606", "flat scalar aggregate");
}

test "E0606 aggregate payload nested struct is rejected" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Inner {
        \\    v: i32
        \\}
        \\
        \\struct Outer {
        \\    inner: Inner
        \\}
        \\
        \\error E {
        \\    out: Outer
        \\}
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0606", 1);
}


// ===========================================================================
// M3-33: comptime reflection builtins + type layout
// ===========================================================================

test "positive: comptime reflection struct size/align/fieldCount/typeKind" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Point {
        \\    x: i32
        \\    y: i32
        \\}
        \\
        \\const SZ: usize = comptime {
        \\    @sizeOf(Point)
        \\};
        \\const AL: usize = comptime {
        \\    @alignOf(Point)
        \\};
        \\const FC: usize = comptime {
        \\    @fieldCount(Point)
        \\};
        \\const K: i32 = comptime {
        \\    @typeKind(Point)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(SZ as i64);
        \\    @print_i(AL as i64);
        \\    @print_i(FC as i64);
        \\    @print_i(K as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "SZ"));
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "AL"));
    try testing.expectEqual(@as(i128, 2), comptimeConstInt(&prog, &file, "FC"));
    try testing.expectEqual(@as(i128, 5), comptimeConstInt(&prog, &file, "K"));
}

test "positive: comptime reflection fixed array layout" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const SZ: usize = comptime {
        \\    @sizeOf([4]i32)
        \\};
        \\const AL: usize = comptime {
        \\    @alignOf([4]i32)
        \\};
        \\const K: i32 = comptime {
        \\    @typeKind([4]i32)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(SZ as i64);
        \\    @print_i(AL as i64);
        \\    @print_i(K as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(i128, 16), comptimeConstInt(&prog, &file, "SZ"));
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "AL"));
    try testing.expectEqual(@as(i128, 7), comptimeConstInt(&prog, &file, "K"));
}

test "positive: comptime reflection enum layout and kind" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\enum Color {
        \\    red
        \\    green
        \\    blue
        \\}
        \\
        \\const SZ: usize = comptime {
        \\    @sizeOf(Color)
        \\};
        \\const AL: usize = comptime {
        \\    @alignOf(Color)
        \\};
        \\const K: i32 = comptime {
        \\    @typeKind(Color)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(SZ as i64);
        \\    @print_i(AL as i64);
        \\    @print_i(K as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "SZ"));
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "AL"));
    try testing.expectEqual(@as(i128, 6), comptimeConstInt(&prog, &file, "K"));
}

test "positive: comptime reflection nested struct layout" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\struct Inner {
        \\    v: i32
        \\}
        \\
        \\struct Outer {
        \\    a: i32
        \\    b: Inner
        \\}
        \\
        \\const SZ: usize = comptime {
        \\    @sizeOf(Outer)
        \\};
        \\const AL: usize = comptime {
        \\    @alignOf(Outer)
        \\};
        \\const FC: usize = comptime {
        \\    @fieldCount(Outer)
        \\};
        \\const K: i32 = comptime {
        \\    @typeKind(Outer)
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(SZ as i64);
        \\    @print_i(AL as i64);
        \\    @print_i(FC as i64);
        \\    @print_i(K as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "SZ"));
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "AL"));
    try testing.expectEqual(@as(i128, 2), comptimeConstInt(&prog, &file, "FC"));
    try testing.expectEqual(@as(i128, 5), comptimeConstInt(&prog, &file, "K"));
}

test "positive: comptime reflection scalar layout and kind table" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const B_SZ: usize = comptime {
        \\    @sizeOf(bool)
        \\};
        \\const B_AL: usize = comptime {
        \\    @alignOf(bool)
        \\};
        \\const B_K: i32 = comptime {
        \\    @typeKind(bool)
        \\};
        \\const I8_SZ: usize = comptime {
        \\    @sizeOf(i8)
        \\};
        \\const U16_SZ: usize = comptime {
        \\    @sizeOf(u16)
        \\};
        \\const I32_SZ: usize = comptime {
        \\    @sizeOf(i32)
        \\};
        \\const I64_SZ: usize = comptime {
        \\    @sizeOf(i64)
        \\};
        \\const F64_SZ: usize = comptime {
        \\    @sizeOf(f64)
        \\};
        \\const F64_AL: usize = comptime {
        \\    @alignOf(f64)
        \\};
        \\const F64_K: i32 = comptime {
        \\    @typeKind(f64)
        \\};
        \\const STR_SZ: usize = comptime {
        \\    @sizeOf(str)
        \\};
        \\const STR_AL: usize = comptime {
        \\    @alignOf(str)
        \\};
        \\const STR_K: i32 = comptime {
        \\    @typeKind(str)
        \\};
        \\const PTR_SZ: usize = comptime {
        \\    @sizeOf(*i32)
        \\};
        \\const PTR_AL: usize = comptime {
        \\    @alignOf(*i32)
        \\};
        \\const PTR_K: i32 = comptime {
        \\    @typeKind(*i32)
        \\};
        \\const INT_K: i32 = comptime {
        \\    @typeKind(i32)
        \\};
        \\const CH_K: i32 = comptime {
        \\    @typeKind(char)
        \\};
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    try testing.expectEqual(@as(i128, 1), comptimeConstInt(&prog, &file, "B_SZ"));
    try testing.expectEqual(@as(i128, 1), comptimeConstInt(&prog, &file, "B_AL"));
    try testing.expectEqual(@as(i128, 2), comptimeConstInt(&prog, &file, "B_K"));
    try testing.expectEqual(@as(i128, 1), comptimeConstInt(&prog, &file, "I8_SZ"));
    try testing.expectEqual(@as(i128, 2), comptimeConstInt(&prog, &file, "U16_SZ"));
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "I32_SZ"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "I64_SZ"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "F64_SZ"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "F64_AL"));
    try testing.expectEqual(@as(i128, 1), comptimeConstInt(&prog, &file, "F64_K"));
    try testing.expectEqual(@as(i128, 16), comptimeConstInt(&prog, &file, "STR_SZ"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "STR_AL"));
    try testing.expectEqual(@as(i128, 4), comptimeConstInt(&prog, &file, "STR_K"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "PTR_SZ"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "PTR_AL"));
    try testing.expectEqual(@as(i128, 8), comptimeConstInt(&prog, &file, "PTR_K"));
    try testing.expectEqual(@as(i128, 0), comptimeConstInt(&prog, &file, "INT_K"));
    try testing.expectEqual(@as(i128, 3), comptimeConstInt(&prog, &file, "CH_K"));
}

test "E0512 comptime reflection layout unsupported type" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const X: usize = comptime {
        \\    @sizeOf(void)
        \\};
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
    try expectDiagContains(&diags, "E0512", "layout is not supported");
}

test "E0512 comptime reflection missing type argument" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const X: usize = comptime {
        \\    @fieldCount(1)
        \\};
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0512", 1);
    try expectDiagContains(&diags, "E0512", "requires a type argument");
}


// ===========================================================================
// M3-35: language-level `shared` + Send/Sync
// ===========================================================================

test "positive: shared class with scalar fields can be spawned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cdecl = try sharedAggDecl(a, .class, "C", &.{
        fieldDecl(a, "x", try i32T(a)),
        fieldDecl(a, "y", try i32T(a)),
    }, true);
    const worker = try fnDecl(a, "worker", &.{paramDecl("c", try named(a, "C"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "c")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("c", try named(a, "C"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = cdecl }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0702 shared class with *mut field cannot be spawned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cdecl = try sharedAggDecl(a, .class, "C", &.{
        fieldDecl(a, "p", try rawPtrOf(a, try i32T(a), true)),
    }, true);
    const worker = try fnDecl(a, "worker", &.{paramDecl("c", try named(a, "C"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "c")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("c", try named(a, "C"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = cdecl }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
    try expectDiagContains(&diags, "E0702", "not Send");
}

test "E0702 non-shared custom class cannot be spawned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cdecl = try sharedAggDecl(a, .class, "C", &.{
        fieldDecl(a, "x", try i32T(a)),
    }, false);
    const worker = try fnDecl(a, "worker", &.{paramDecl("c", try named(a, "C"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "c")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("c", try named(a, "C"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = cdecl }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
}

test "positive: shared struct with scalar fields can be spawned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sdecl = try sharedAggDecl(a, .struct_, "S", &.{
        fieldDecl(a, "x", try i32T(a)),
    }, true);
    const worker = try fnDecl(a, "worker", &.{paramDecl("s", try named(a, "S"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "s")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("s", try named(a, "S"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = sdecl }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "E0702 nested shared struct containing a pointer field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inner = try sharedAggDecl(a, .struct_, "Inner", &.{
        fieldDecl(a, "p", try rawPtrOf(a, try i32T(a), true)),
    }, true);
    const outer = try sharedAggDecl(a, .struct_, "Outer", &.{
        fieldDecl(a, "inner", try named(a, "Inner")),
    }, true);
    const worker = try fnDecl(a, "worker", &.{paramDecl("o", try named(a, "Outer"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "o")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("o", try named(a, "Outer"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = inner }, .{ .struct_decl = outer }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectCodeCount(&diags, "E0702", 1);
}

test "positive: shared class with a str field can be spawned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cdecl = try sharedAggDecl(a, .class, "C", &.{
        fieldDecl(a, "name", try named(a, "str")),
        fieldDecl(a, "x", try i32T(a)),
    }, true);
    const worker = try fnDecl(a, "worker", &.{paramDecl("c", try named(a, "C"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "c")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("c", try named(a, "C"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = cdecl }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "positive: shared type annotation marks a non-shared class for spawning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cdecl = try sharedAggDecl(a, .class, "C", &.{
        fieldDecl(a, "x", try i32T(a)),
    }, false);
    const worker = try fnDecl(a, "worker", &.{paramDecl("c", try namedShared(a, "C"))}, null, try mkBlock(a, &.{}, null));
    const scope_expr = try scopeBlockExpr(a, try mkBlock(a, &.{
        try spawnStmt(a, try callExpr(a, try ident(a, "worker"), &.{try ident(a, "c")}), false),
    }, null));
    const main_body = try mkBlock(a, &.{try exprStmt(a, scope_expr)}, null);
    const main_fn = try fnDecl(a, "main", &.{paramDecl("c", try named(a, "C"))}, try errOf(a, try named(a, "void")), main_body);
    var file = try mkFile(a, "main", &.{}, &.{ .{ .struct_decl = cdecl }, .{ .fn_decl = worker }, .{ .fn_decl = main_fn } });
    const diags = try runChecked(&arena, &file);
    try expectClean(&diags);
}

test "comptime: loop-generated integer lookup table (M3-39)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const SQ: [4]i32 = comptime {
        \\    var t = [0, 0, 0, 0];
        \\    var i = 0;
        \\    while (i < 4) {
        \\        t[i] = i * i;
        \\        i += 1;
        \\    }
        \\    t
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(SQ[3] as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    defer parse_diags.deinit();
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var found = false;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| {
            if (prog.comptime_values.get(cd.value)) |cv| {
                if (cv.array_items) |items| {
                    if (items.len == 4 and items[0] == 0 and items[1] == 1 and items[2] == 4 and items[3] == 9) found = true;
                }
            }
        },
        else => {},
    };
    try testing.expect(found);
}

test "comptime: table generated from a pure comptime function call (M3-39)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\fn poly(x: i32) -> i32 {
        \\    return 2 * x + 3;
        \\}
        \\
        \\const V: [3]i32 = comptime {
        \\    var t = [0, 0, 0];
        \\    var i = 0;
        \\    while (i < 3) {
        \\        t[i] = poly(i);
        \\        i += 1;
        \\    }
        \\    t
        \\};
        \\
        \\fn main() -> !void {
        \\    @print_i(V[2] as i64);
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    defer parse_diags.deinit();
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try expectClean(&diags);
    var found = false;
    for (file.items) |item| switch (item) {
        .const_decl => |cd| {
            if (prog.comptime_values.get(cd.value)) |cv| {
                if (cv.array_items) |items| {
                    if (items.len == 3 and items[0] == 3 and items[1] == 5 and items[2] == 7) found = true;
                }
            }
        },
        else => {},
    };
    try testing.expect(found);
}

test "negative: comptime index assignment out of bounds is E0512 (M3-39)" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\module main;
        \\
        \\const B: [2]i32 = comptime {
        \\    var t = [0, 0];
        \\    t[5] = 1;
        \\    t
        \\};
        \\
        \\fn main() -> !void {
        \\}
    ;
    var parse_diags = diag.DiagBag.init(a);
    defer parse_diags.deinit();
    var file = try parser.parseFile(a, source, &parse_diags);
    try expectClean(&parse_diags);
    var ctx = try types.TypeCtx.init(a);
    defer ctx.deinit();
    var diags = diag.DiagBag.init(a);
    var prog = try check(a, &ctx, &file, &diags);
    defer prog.deinit();
    try testing.expect(countCode(&diags, "E0512") >= 1);
}
