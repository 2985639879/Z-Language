//! Resolved type representation and the "checked program" contract.
//!
//! This is the interface between the semantic checker (`checker.zig`) and the
//! C backend (`codegen_c.zig`). The checker fills a `Program`; codegen only
//! reads it.
//!
//! Spec references: §4 (types & ownership), §5 (generics/monomorphization),
//! §6 (error unions), §14.2 (API design: explicit allocators, error types).
//!
//! NOTE: this file is OWNED BY THE LEAD. Do not edit it without asking.

const std = @import("std");
const ast = @import("ast.zig");

pub const TypeId = u32;
/// Index 0 is always `.unknown` so that "missing" can be `0`.
pub const unknown_type: TypeId = 0;

pub const IntInfo = struct {
    bits: u16,
    signed: bool,

    pub fn name(self: IntInfo) []const u8 {
        return switch (self.bits) {
            8 => if (self.signed) "i8" else "u8",
            16 => if (self.signed) "i16" else "u16",
            32 => if (self.signed) "i32" else "u32",
            64 => if (self.signed) "i64" else "u64",
            else => if (self.signed) "int" else "uint",
        };
    }
};

pub const FloatInfo = struct { bits: u16 };

pub const Type = union(enum) {
    unknown,
    void,
    bool_,
    char_,
    /// `usize`/`isize` are modelled as 64-bit ints with `isize_name` semantics:
    /// codegen maps `.usize`/`.isize` to `size_t`/`ptrdiff_t` via named types.
    int: IntInfo,
    float: FloatInfo,
    /// `[]const u8` — a borrowed string slice.
    str,
    slice: TypeId,
    /// `[*]T`
    many_ptr: TypeId,
    array: Array,
    optional: TypeId,
    error_union: TypeId,
    ptr: Ptr,
    raw_ptr: Ptr,
    /// User aggregate / enum / interface, referenced by declared name.
    named: []const u8,
    func: Func,
    /// Integer literal before checking; unifies with any integer type.
    comptime_int,
    comptime_float,
    null_type,

    pub const Array = struct { len: u64, elem: TypeId };
    pub const Ptr = struct { child: TypeId, mutable: bool };
    pub const Func = struct { params: []const TypeId, ret: TypeId };
};

/// Interned type context. Interning is linear-scan dedup: the compiler deals
/// with tens of types, not millions, so this is an accepted
/// `non-optimized-path` (§2.4 exception).
pub const TypeCtx = struct {
    alloc: std.mem.Allocator,
    types: std.ArrayList(Type),

    pub fn init(alloc: std.mem.Allocator) !TypeCtx {
        var self = TypeCtx{ .alloc = alloc, .types = std.ArrayList(Type).init(alloc) };
        try self.types.append(.unknown);
        return self;
    }

    pub fn deinit(self: *TypeCtx) void {
        self.types.deinit();
    }

    pub fn add(self: *TypeCtx, t: Type) !TypeId {
        for (self.types.items, 0..) |existing, i| {
            if (eql(existing, t)) return @intCast(i);
        }
        try self.types.append(t);
        return @intCast(self.types.items.len - 1);
    }

    pub fn get(self: *const TypeCtx, id: TypeId) Type {
        if (id >= self.types.items.len) return .unknown;
        return self.types.items[id];
    }

    pub fn eql(a: Type, b: Type) bool {
        if (@as(std.meta.Tag(Type), a) != @as(std.meta.Tag(Type), b)) return false;
        return switch (a) {
            .int => |x| x.bits == b.int.bits and x.signed == b.int.signed,
            .float => |x| x.bits == b.float.bits,
            .slice => |x| x == b.slice,
            .many_ptr => |x| x == b.many_ptr,
            .optional => |x| x == b.optional,
            .error_union => |x| x == b.error_union,
            .array => |x| x.len == b.array.len and x.elem == b.array.elem,
            .ptr => |x| x.child == b.ptr.child and x.mutable == b.ptr.mutable,
            .raw_ptr => |x| x.child == b.raw_ptr.child and x.mutable == b.raw_ptr.mutable,
            .named => |x| std.mem.eql(u8, x, b.named),
            .func => |x| blk: {
                if (x.params.len != b.func.params.len) break :blk false;
                for (x.params, b.func.params) |pa, pb| if (pa != pb) break :blk false;
                break :blk x.ret == b.func.ret;
            },
            else => true,
        };
    }

    pub fn isInteger(self: *const TypeCtx, id: TypeId) bool {
        return switch (self.get(id)) {
            .int, .comptime_int => true,
            else => false,
        };
    }

    pub fn isFloat(self: *const TypeCtx, id: TypeId) bool {
        return switch (self.get(id)) {
            .float, .comptime_float => true,
            else => false,
        };
    }

    pub fn isNumeric(self: *const TypeCtx, id: TypeId) bool {
        return self.isInteger(id) or self.isFloat(id);
    }

    pub fn isErrorUnion(self: *const TypeCtx, id: TypeId) bool {
        return self.get(id) == .error_union;
    }

    pub fn isOptional(self: *const TypeCtx, id: TypeId) bool {
        return self.get(id) == .optional;
    }

    pub fn isPointerLike(self: *const TypeCtx, id: TypeId) bool {
        return switch (self.get(id)) {
            .ptr, .raw_ptr, .many_ptr, .slice, .str => true,
            else => false,
        };
    }

    /// §4.2.3: `Copy` types are byte-copyable, have no heap members and no
    /// internal references. Aggregates are Copy only if all fields are Copy;
    /// that decision lives in the checker, which calls back into this helper.
    pub fn isTriviallyCopy(self: *const TypeCtx, id: TypeId) bool {
        return switch (self.get(id)) {
            .void, .bool_, .char_, .int, .float, .str, .many_ptr, .ptr, .raw_ptr, .null_type => true,
            .array => |a| self.isTriviallyCopy(a.elem),
            .optional => |t| self.isTriviallyCopy(t),
            .error_union => |t| self.isTriviallyCopy(t),
            else => false,
        };
    }

    /// Human readable rendering, used by diagnostics. Allocates from the
    /// type context's allocator (arena) — diagnostics only, never hot path.
    pub fn describe(self: *const TypeCtx, id: TypeId) []const u8 {
        return self.describeInner(id, 0) catch "<type>";
    }

    fn describeInner(self: *const TypeCtx, id: TypeId, depth: u32) ![]const u8 {
        if (depth > 8) return "<deep>";
        const t = self.get(id);
        return switch (t) {
            .unknown => "<unknown>",
            .void => "void",
            .bool_ => "bool",
            .char_ => "char",
            .int => |i| i.name(),
            .float => |f| if (f.bits == 32) "f32" else "f64",
            .str => "str",
            .slice => |e| try std.fmt.allocPrint(self.alloc, "[]{s}", .{try self.describeInner(e, depth + 1)}),
            .many_ptr => |e| try std.fmt.allocPrint(self.alloc, "[*]{s}", .{try self.describeInner(e, depth + 1)}),
            .array => |a| try std.fmt.allocPrint(self.alloc, "[{d}]{s}", .{ a.len, try self.describeInner(a.elem, depth + 1) }),
            .optional => |e| try std.fmt.allocPrint(self.alloc, "?{s}", .{try self.describeInner(e, depth + 1)}),
            .error_union => |e| try std.fmt.allocPrint(self.alloc, "!{s}", .{try self.describeInner(e, depth + 1)}),
            .ptr => |p| try std.fmt.allocPrint(self.alloc, "&{s}{s}", .{ if (p.mutable) "mut " else "", try self.describeInner(p.child, depth + 1) }),
            .raw_ptr => |p| try std.fmt.allocPrint(self.alloc, "*{s}{s}", .{ if (p.mutable) "mut " else "", try self.describeInner(p.child, depth + 1) }),
            .named => |n| n,
            .func => |f| blk: {
                const ret = try self.describeInner(f.ret, depth + 1);
                break :blk try std.fmt.allocPrint(self.alloc, "fn (...) -> {s}", .{ret});
            },
            .comptime_int => "{comptime_int}",
            .comptime_float => "{comptime_float}",
            .null_type => "null",
        };
    }
};

// ---------------------------------------------------------------------------
// Program: the checker's output, the backend's input.
// ---------------------------------------------------------------------------

pub const ParamInfo = struct {
    name: []const u8,
    ty: TypeId,
    mutable: bool,
};

pub const FnSig = struct {
    name: []const u8,
    params: []const ParamInfo,
    ret: TypeId,
    decl: *const ast.FnDecl,
    /// Generic instantiations share the declaration; this is non-empty for
    /// monomorphized copies (§5.1).
    type_arg_names: []const []const u8 = &.{},
};

pub const FieldInfo = struct {
    name: []const u8,
    ty: TypeId,
    public: bool,
};

pub const AggregateInfo = struct {
    name: []const u8,
    kind: ast.AggregateKind,
    fields: []const FieldInfo,
    /// Method name -> declaration (static dispatch, §4.4.1).
    methods: std.StringHashMap(*const ast.FnDecl),
    generics: []const ast.GenericParam,

    pub fn fieldIndex(self: *const AggregateInfo, name: []const u8) ?usize {
        for (self.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return i;
        return null;
    }
};

pub const VariantInfo = struct {
    name: []const u8,
    payload: ?TypeId,
    tag: u32,
};

pub const EnumInfo = struct {
    name: []const u8,
    variants: []const VariantInfo,
};

pub const InterfaceInfo = struct {
    name: []const u8,
    methods: std.StringHashMap(*const ast.FnDecl),
};

/// Concrete error set (RFC-0002). Variant codes are the same global codes stored
/// in `Program.error_names` (C ABI unchanged: uint32, 0 == ok).
pub const ErrorVariantInfo = struct {
    name: []const u8,
    code: u32,
};

pub const ErrorSetInfo = struct {
    name: []const u8,
    variants: []const ErrorVariantInfo,

    pub fn contains(self: *const ErrorSetInfo, variant: []const u8) bool {
        for (self.variants) |v| if (std.mem.eql(u8, v.name, variant)) return true;
        return false;
    }
    pub fn codeOf(self: *const ErrorSetInfo, variant: []const u8) ?u32 {
        for (self.variants) |v| if (std.mem.eql(u8, v.name, variant)) return v.code;
        return null;
    }
};

pub const ConstInfo = struct {
    name: []const u8,
    ty: TypeId,
};

/// One monomorphized instantiation (§5.1/§5.4). The backend emits one C
/// function/struct per instantiation and relies on the checker for dedup.
pub const Instantiation = struct {
    base_name: []const u8,
    kind: enum { func, aggregate },
    type_args: []const TypeId,
    mangled: []const u8,
    fn_decl: ?*const ast.FnDecl = null,
    struct_decl: ?*const ast.StructDecl = null,
};

pub const Program = struct {
    alloc: std.mem.Allocator,
    types: *TypeCtx,

    /// Type of every checked expression.
    expr_types: std.AutoHashMap(*const ast.Expr, TypeId),
    /// Resolved function signatures by (possibly module-qualified) name.
    fn_sigs: std.StringHashMap(FnSig),
    aggregates: std.StringHashMap(*AggregateInfo),
    enums: std.StringHashMap(*EnumInfo),
    interfaces: std.StringHashMap(*InterfaceInfo),
    consts: std.StringHashMap(ConstInfo),
    /// Global error code assignment. Code 0 is reserved for "ok".
    error_names: std.StringHashMap(u32),
    /// Concrete error sets by name (RFC-0002).
    error_sets: std.StringHashMap(*ErrorSetInfo),
    /// Function -> concrete error set name. Key matches `fn_sigs` keys; an empty
    /// value means "inferred/any" (`!T`). Functions with `Set!T` map to `Set`.
    fn_error_sets: std.StringHashMap([]const u8),
    /// `#[test]` functions in the compilation unit, in declaration order.
    tests: std.ArrayList(*const ast.FnDecl),
    instantiations: std.ArrayList(Instantiation),
    main_fn: ?*const ast.FnDecl = null,

    pub fn init(alloc: std.mem.Allocator, types: *TypeCtx) Program {
        return .{
            .alloc = alloc,
            .types = types,
            .expr_types = std.AutoHashMap(*const ast.Expr, TypeId).init(alloc),
            .fn_sigs = std.StringHashMap(FnSig).init(alloc),
            .aggregates = std.StringHashMap(*AggregateInfo).init(alloc),
            .enums = std.StringHashMap(*EnumInfo).init(alloc),
            .interfaces = std.StringHashMap(*InterfaceInfo).init(alloc),
            .consts = std.StringHashMap(ConstInfo).init(alloc),
            .error_names = std.StringHashMap(u32).init(alloc),
            .error_sets = std.StringHashMap(*ErrorSetInfo).init(alloc),
            .fn_error_sets = std.StringHashMap([]const u8).init(alloc),
            .tests = std.ArrayList(*const ast.FnDecl).init(alloc),
            .instantiations = std.ArrayList(Instantiation).init(alloc),
        };
    }

    pub fn deinit(self: *Program) void {
        self.expr_types.deinit();
        var it = self.fn_sigs.iterator();
        while (it.next()) |e| self.alloc.free(e.value_ptr.params);
        self.fn_sigs.deinit();
        self.aggregates.deinit();
        self.enums.deinit();
        self.interfaces.deinit();
        self.consts.deinit();
        self.error_names.deinit();
        self.error_sets.deinit();
        self.fn_error_sets.deinit();
        self.tests.deinit();
        self.instantiations.deinit();
    }

    pub fn typeOf(self: *const Program, e: *const ast.Expr) TypeId {
        return self.expr_types.get(e) orelse unknown_type;
    }

    pub fn setTypeOf(self: *Program, e: *const ast.Expr, ty: TypeId) !void {
        try self.expr_types.put(e, ty);
    }

    pub fn errorSet(self: *const Program, name: []const u8) ?*const ErrorSetInfo {
        return self.error_sets.get(name);
    }

    /// Concrete error set of a function, or null for inferred/any.
    pub fn errorSetOfFn(self: *const Program, fn_name: []const u8) ?[]const u8 {
        const named = self.fn_error_sets.get(fn_name) orelse return null;
        if (named.len == 0) return null;
        return named;
    }

    pub fn lookupFn(self: *const Program, name: []const u8) ?*const FnSig {
        return self.fn_sigs.getPtr(name);
    }

    /// Resolve `Type.method` for static dispatch. Returns null if unknown.
    pub fn findMethod(self: *const Program, type_id: TypeId, name: []const u8) ?*const ast.FnDecl {
        const t = self.types.get(type_id);
        const agg_name = switch (t) {
            .named => |n| n,
            else => return null,
        };
        const agg = self.aggregates.get(agg_name) orelse return null;
        return agg.methods.get(name);
    }
};

test "type ctx interning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = try TypeCtx.init(arena.allocator());
    defer ctx.deinit();

    const i32_ty = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const i32_ty2 = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    try std.testing.expectEqual(i32_ty, i32_ty2);

    const slice = try ctx.add(.{ .slice = i32_ty });
    try std.testing.expectEqualStrings("[]i32", ctx.describe(slice));
}
