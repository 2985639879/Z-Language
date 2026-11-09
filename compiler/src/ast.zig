//! Z language abstract syntax tree — the frozen contract between
//! `parser.zig`, `checker.zig`, `codegen_c.zig`, `fmt.zig` and `zui.zig`.
//!
//! Design notes:
//!  * Every expression and statement variant carries a `span` so that the
//!    checker and codegen can emit precise diagnostics (§3.1, §6).
//!  * Slices are allocated in the compiler arena; the AST is immutable after
//!    parsing (the checker annotates via side tables, not by mutating nodes).
//!  * Naming follows the Z surface language, not Zig: `class`, `interface`,
//!    `!T`, `?T`, `&mut T`, `try { ... }`, block-level try, etc.
//!
//! NOTE: this file is OWNED BY THE LEAD. Do not edit it without asking.

const std = @import("std");
const diag = @import("diag.zig");

pub const Span = diag.Span;

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

pub const TypeRef = union(enum) {
    /// Named type: primitives (`i32`, `bool`, ...) and user types (`List<T>`).
    named: Named,
    /// Integer literal used as a **value generic argument**: `Buf<i32, 4>` (RFC-0015).
    /// Never a value type: checker/instantiate must resolve it to a comptime value.
    int_lit: u64,
    /// `[N]T` where `N` is a comptime value parameter (RFC-0015); resolved to
    /// `array` during instantiation.
    array_param: struct { name: []const u8, elem: *TypeRef },
    /// `[]T`
    slice: *TypeRef,
    /// `[*]T` — many-item pointer, only legal in `unsafe` modules (§4.1.4).
    many_ptr: *TypeRef,
    /// `[N]T`
    array: Array,
    /// `[_]T` — length inferred from the initializer / literal (§19.1).
    inferred_array: *TypeRef,
    /// `?T`
    optional: *TypeRef,
    /// `!T` — inferred error union; `!void` uses `named` named "void".
    error_union: *TypeRef,
    /// `Set!T` — concrete error set union (RFC-0002).
    error_set_union: struct { set: []const u8, payload: *TypeRef },
    /// `&T` / `&mut T`
    ptr: Ptr,
    /// `*T` / `*mut T` — raw pointer, unsafe only.
    raw_ptr: Ptr,
    /// `fn (params) -> ret` — function type (used for handlers/fields).
    func: Func,

    pub const Named = struct {
        name: []const u8,
        args: []const *TypeRef = &.{},
        /// `shared Foo` — language-level shared marker (§4.1, M3-35). Default false.
        shared: bool = false,
    };
    pub const Array = struct {
        len: u64,
        elem: *TypeRef,
    };
    pub const Ptr = struct {
        child: *TypeRef,
        mutable: bool,
    };
    pub const Func = struct {
        params: []const *TypeRef,
        ret: ?*TypeRef = null,
    };

    pub fn isErrorUnion(self: TypeRef) bool {
        return self == .error_union or self == .error_set_union;
    }

    /// Deep structural equality (used by the checker for constraint checks).
    pub fn eql(a: TypeRef, b: TypeRef) bool {
        if (@as(std.meta.Tag(TypeRef), a) != @as(std.meta.Tag(TypeRef), b)) return false;
        return switch (a) {
            .named => |x| std.mem.eql(u8, x.name, b.named.name) and
                x.args.len == b.named.args.len and blk: {
                for (x.args, b.named.args) |xa, xb| {
                    if (!eql(xa.*, xb.*)) break :blk false;
                }
                break :blk true;
            },
            .slice => |x| eql(x.*, b.slice.*),
            .many_ptr => |x| eql(x.*, b.many_ptr.*),
            .optional => |x| eql(x.*, b.optional.*),
            .error_union => |x| eql(x.*, b.error_union.*),
            .error_set_union => |x| std.mem.eql(u8, x.set, b.error_set_union.set) and
                eql(x.payload.*, b.error_set_union.payload.*),
            .array => |x| x.len == b.array.len and eql(x.elem.*, b.array.elem.*),
            .inferred_array => |x| eql(x.*, b.inferred_array.*),
            .ptr => |x| x.mutable == b.ptr.mutable and eql(x.child.*, b.ptr.child.*),
            .raw_ptr => |x| x.mutable == b.raw_ptr.mutable and eql(x.child.*, b.raw_ptr.child.*),
            .func => |x| blk: {
                if (x.params.len != b.func.params.len) break :blk false;
                for (x.params, b.func.params) |pa, pb| {
                    if (!eql(pa.*, pb.*)) break :blk false;
                }
                const xr = x.ret orelse break :blk b.func.ret == null;
                const br = b.func.ret orelse break :blk false;
                break :blk eql(xr.*, br.*);
            },
        };
    }
};

// ---------------------------------------------------------------------------
// Expressions
// ---------------------------------------------------------------------------

pub const UnaryOp = enum {
    neg, // -
    not, // not
    bit_not, // ~
    deref, // *
    addr_of, // &
    addr_of_mut, // &mut
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    and_,
    or_,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
};

pub const AssignOp = enum {
    assign,
    add,
    sub,
    mul,
    div,
    mod,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
};

pub const FieldInit = struct {
    name: []const u8,
    value: *Expr,
    span: Span,
};

pub const Expr = union(enum) {
    int_lit: struct { text: []const u8, span: Span },
    float_lit: struct { text: []const u8, span: Span },
    string_lit: struct { text: []const u8, span: Span }, // decoded bytes owned by arena
    char_lit: struct { value: u8, span: Span },
    bool_lit: struct { value: bool, span: Span },
    null_lit: struct { span: Span },
    ident: struct { name: []const u8, span: Span },
    self_ref: struct { span: Span },
    field: struct { obj: *Expr, name: []const u8, span: Span },
    index: struct { obj: *Expr, index: *Expr, span: Span },
    slice_expr: struct { obj: *Expr, start: ?*Expr, end: ?*Expr, span: Span },
    call: struct {
        callee: *Expr,
        args: []const *Expr,
        /// Turbofish / explicit type arguments: `f<i32>(x)` (RFC-0007).
        type_args: []const *TypeRef = &.{},
        span: Span,
    },
    unary: struct { op: UnaryOp, operand: *Expr, span: Span },
    binary: struct { op: BinaryOp, lhs: *Expr, rhs: *Expr, span: Span },
    struct_init: struct {
        type_name: []const u8,
        /// Explicit type arguments: `Box<i32> { ... }` (RFC-0007).
        type_args: []const *TypeRef = &.{},
        fields: []const FieldInit,
        span: Span,
    },
    /// Array literal: `[3]i32{1,2,3}`, `[_]i32{...}` or `[3]i32{ a, b, c }`.
    /// `ty` is null only for `[_]T{...}` with elided element type (not M1).
    array_lit: struct { ty: ?*TypeRef, elems: []const *Expr, span: Span },
    /// `.variant` (payload == null) or `.variant(expr)`.
    enum_lit: struct { name: []const u8, payload: ?*Expr, span: Span },
    cast: struct { operand: *Expr, ty: *TypeRef, span: Span },
    try_expr: struct { operand: *Expr, span: Span },
    try_block: struct { block: *Block, error_set: ?[]const u8, span: Span },
    catch_expr: struct { operand: *Expr, binding: ?[]const u8, handler: *Expr, span: Span },
    orelse_expr: struct { operand: *Expr, fallback: *Expr, span: Span },
    unwrap: struct { operand: *Expr, span: Span }, // `x.?`
    builtin: struct {
        name: []const u8,
        args: []const *Expr,
        /// Type argument for builtins that take a type: `@sizeOf(T)` (RFC-0007).
        type_arg: ?*TypeRef = null,
        span: Span,
    },
    if_expr: *IfExpr,
    match_expr: *MatchExpr,
    /// `comptime { ... }` — compile-time evaluated block expression (§5.3, RFC-0004).
    /// Value is the block's tail expression; only scalar int/bool results allowed.
    comptime_block: struct { block: *Block, span: Span },
    block: *Block,
    /// `unsafe { ... }` — raw-pointer operations are only allowed inside (§4.1.4, §10.6).
    unsafe_block: struct { block: *Block, span: Span },
    /// `scope { ... }` — structured concurrency scope (§10.1.1, RFC-0009).
    scope_block: struct { body: *Block, span: Span },
};

pub const IfExpr = struct {
    branches: []const Branch,
    else_block: ?*Block,
    span: Span,

    pub const Branch = struct {
        cond: *Expr,
        capture: ?[]const u8, // `if (maybe) |v|`
        then: *Block,
    };
};

pub const Pattern = union(enum) {
    variant: struct { name: []const u8, binding: ?[]const u8, span: Span },
    bind: struct { name: []const u8, span: Span },
    int_lit: struct { value: i64, span: Span },
    bool_lit: struct { value: bool, span: Span },
    string_lit: struct { text: []const u8, span: Span },
    wildcard: struct { span: Span },
};

pub const MatchExpr = struct {
    subject: *Expr,
    arms: []const Arm,
    span: Span,

    pub const Arm = struct {
        pattern: Pattern,
        body: *Block,
    };
};

// ---------------------------------------------------------------------------
// Statements
// ---------------------------------------------------------------------------

pub const Block = struct {
    stmts: []const *Stmt,
    tail: ?*Expr, // trailing expression (block-as-expression)
    span: Span,
};

pub const Stmt = union(enum) {
    let_decl: struct {
        name: []const u8,
        ty: ?*TypeRef,
        init: ?*Expr,
        is_var: bool, // `let` (false) vs `var` (true)
        span: Span,
    },
    expr_stmt: struct { expr: *Expr, span: Span },
    assign: struct { target: *Expr, op: AssignOp, value: *Expr, span: Span },
    return_stmt: struct { value: ?*Expr, span: Span },
    break_stmt: struct { span: Span },
    continue_stmt: struct { span: Span },
    defer_stmt: struct { body: *Stmt, span: Span },
    while_stmt: struct { cond: *Expr, body: *Block, span: Span },
    for_stmt: struct {
        binding: []const u8,
        iter: *Expr,
        body: *Block,
        span: Span,
    },
    block_stmt: struct { block: *Block, span: Span },
    /// `spawn f(args);` (child of the enclosing `scope`) or `detach f(args);`
    /// (explicit detached task, §10.1.1, RFC-0009). `callee` is always the full
    /// **call expression** `f(args)` so args/type_args are available via
    /// `callee.call`; a non-call callee is rejected by the checker (E0713).
    spawn_stmt: struct { callee: *Expr, detach: bool, span: Span },
};

// ---------------------------------------------------------------------------
// Items
// ---------------------------------------------------------------------------

pub const Visibility = enum { private, public };

pub const GenericParam = struct {
    name: []const u8,
    constraints: []const []const u8 = &.{},
    /// `comptime N: usize` — value parameter (RFC-0015). Only `usize` values are
    /// supported in M2; value args appear as `TypeRef.int_lit`.
    is_comptime: bool = false,
};

pub const Param = struct {
    name: []const u8,
    ty: *TypeRef,
    is_mut: bool = false,
    is_self: bool = false,
    span: Span,
};

pub const FnDecl = struct {
    name: []const u8,
    params: []const Param,
    ret: ?*TypeRef, // null means `void`
    body: ?*Block, // null for `extern fn` / interface method
    visibility: Visibility = .private,
    generics: []const GenericParam = &.{},
    is_extern: bool = false,
    /// Attributes such as `#[test]`, `#[bench]`, `#[fuzz]` (§19.1).
    attrs: []const []const u8 = &.{},
    span: Span,

    pub fn hasAttr(self: *const FnDecl, name: []const u8) bool {
        for (self.attrs) |a| if (std.mem.eql(u8, a, name)) return true;
        return false;
    }
    pub fn isTest(self: *const FnDecl) bool {
        return self.hasAttr("test");
    }
};

pub const FieldDecl = struct {
    name: []const u8,
    ty: *TypeRef,
    visibility: Visibility = .private,
    span: Span,
};

pub const AggregateKind = enum { struct_, class, union_ };

pub const StructDecl = struct {
    kind: AggregateKind,
    name: []const u8,
    visibility: Visibility = .private,
    generics: []const GenericParam = &.{},
    fields: []const FieldDecl,
    methods: []const *FnDecl,
    span: Span,
    /// `shared class C { ... }` / `shared struct S` (M3-35).
    is_shared: bool = false,
};

pub const EnumVariant = struct {
    name: []const u8,
    payload: ?*TypeRef = null,
    span: Span,
};

pub const EnumDecl = struct {
    name: []const u8,
    visibility: Visibility = .private,
    /// Generic type parameters (`enum Maybe<T> { ... }`), RFC-0005.
    generics: []const GenericParam = &.{},
    variants: []const EnumVariant,
    span: Span,
};

pub const InterfaceDecl = struct {
    name: []const u8,
    visibility: Visibility = .private,
    /// RFC-0019: generic interface parameters (`interface Container<T>`).
    generics: []const GenericParam = &.{},
    methods: []const *FnDecl,
    span: Span,
};

pub const ImplDecl = struct {
    interface: []const u8,
    /// RFC-0019: type arguments on the interface (`impl Container<i32> for ...`).
    interface_args: []const *TypeRef = &.{},
    target: []const u8,
    /// RFC-0019: type arguments on the target (`for Box<i32>`).
    target_args: []const *TypeRef = &.{},
    methods: []const *FnDecl,
    span: Span,
};

pub const ConstDecl = struct {
    name: []const u8,
    ty: ?*TypeRef,
    value: *Expr,
    visibility: Visibility = .private,
    span: Span,
};

pub const ErrorVariant = struct {
    name: []const u8,
    /// RFC-0003 M3-11: optional payload type (`Variant: i32`). Restricted to
    /// scalar/string payloads (checker enforced) in the current ABI.
    payload: ?*TypeRef = null,
    span: Span,
};

/// `error Name { variant, ... }` — concrete error set (RFC-0002).
pub const ErrorSetDecl = struct {
    name: []const u8,
    variants: []const ErrorVariant,
    visibility: Visibility = .private,
    span: Span,
};

pub const ImportDecl = struct {
    module: []const u8,
    alias: ?[]const u8, // `import std.text as text`
    span: Span,
};

pub const Item = union(enum) {
    fn_decl: *FnDecl,
    struct_decl: *StructDecl,
    enum_decl: *EnumDecl,
    interface_decl: *InterfaceDecl,
    impl_decl: *ImplDecl,
    const_decl: *ConstDecl,
    error_set_decl: *ErrorSetDecl,
};

pub const File = struct {
    module: []const u8 = "",
    /// `#![unsafe]` — module opts into raw pointers (§4.1.4). M1: parsed by frontend.
    is_unsafe: bool = false,
    imports: []const ImportDecl,
    items: []const Item,
    span: Span,
};

// ---------------------------------------------------------------------------
// Span helpers (kept here so checker/codegen do not each re-implement them)
// ---------------------------------------------------------------------------

pub fn exprSpan(e: *const Expr) Span {
    return switch (e.*) {
        .int_lit => |x| x.span,
        .float_lit => |x| x.span,
        .string_lit => |x| x.span,
        .char_lit => |x| x.span,
        .bool_lit => |x| x.span,
        .null_lit => |x| x.span,
        .ident => |x| x.span,
        .self_ref => |x| x.span,
        .field => |x| x.span,
        .index => |x| x.span,
        .slice_expr => |x| x.span,
        .call => |x| x.span,
        .unary => |x| x.span,
        .binary => |x| x.span,
        .struct_init => |x| x.span,
        .array_lit => |x| x.span,
        .enum_lit => |x| x.span,
        .cast => |x| x.span,
        .try_expr => |x| x.span,
        .try_block => |x| x.span,
        .catch_expr => |x| x.span,
        .orelse_expr => |x| x.span,
        .unwrap => |x| x.span,
        .builtin => |x| x.span,
        .if_expr => |x| x.span,
        .match_expr => |x| x.span,
        .comptime_block => |x| x.span,
        .block => |x| x.span,
        .unsafe_block => |x| x.span,
        .scope_block => |x| x.span,
    };
}

pub fn stmtSpan(s: *const Stmt) Span {
    return switch (s.*) {
        .let_decl => |x| x.span,
        .expr_stmt => |x| x.span,
        .assign => |x| x.span,
        .return_stmt => |x| x.span,
        .break_stmt => |x| x.span,
        .continue_stmt => |x| x.span,
        .defer_stmt => |x| x.span,
        .while_stmt => |x| x.span,
        .for_stmt => |x| x.span,
        .block_stmt => |x| x.span,
        .spawn_stmt => |x| x.span,
    };
}

pub fn itemSpan(i: *const Item) Span {
    return switch (i.*) {
        .fn_decl => |x| x.span,
        .struct_decl => |x| x.span,
        .enum_decl => |x| x.span,
        .interface_decl => |x| x.span,
        .impl_decl => |x| x.span,
        .const_decl => |x| x.span,
        .error_set_decl => |x| x.span,
    };
}
