//! Z -> C99 backend. OWNER: backend teammate.
//!
//! Zero-allocation error model (§6.3, §13.1): error unions lower to a tagged
//! struct `{ uint32_t err; T val; }` returned by value; `!void` lowers to a
//! bare `uint32_t`. No setjmp/longjmp, no unwinding.
//! Optionals lower to `{ bool has; T val; }` (§13.2).
//! Safety checks are kept on (§8.4, §13.4): array index bounds, integer
//! overflow, null unwrap. `unsafe { ... }` blocks only lift raw-pointer
//! restrictions, never the safety checks.
//!
//! Input contract: one or more modules (main first, imports after). The
//! pipeline merges nothing here — codegen understands per-module names,
//! `import X as Y` aliases, per-module functions and consts, and emits a
//! single self-contained C translation unit. `types.Program` is only used as
//! a *type oracle* for expressions whose type the checker resolved; codegen
//! also has a syntactic type inference fallback so that golden tests can run
//! without the checker.
//!
//! Determinism: functions/aggregates are emitted in declaration order, error
//! codes are sorted, so two runs produce byte-identical C.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");
const diag = @import("diag.zig");

// ---------------------------------------------------------------------------
// Public interface
// ---------------------------------------------------------------------------

pub const ModuleInput = struct {
    /// Logical module name, e.g. "main" or "std.io".
    name: []const u8,
    /// Source path used in `#line` directives and diagnostics.
    path: []const u8,
    file: *const ast.File,
};

pub const Options = struct {
    /// Checked program, when available. Used as a type oracle only.
    program: ?*const types.Program = null,
    /// main module first, imported modules after.
    modules: []const ModuleInput,
    /// Emit a C `main` that runs every `#[test]` function instead of the
    /// program entry point.
    test_mode: bool = false,
    /// Where codegen-level diagnostics (unsupported constructs) are reported.
    diags: ?*diag.DiagBag = null,
};

/// Emit one self-contained C99 translation unit (which `#include "zrt.h"`).
pub fn emit(alloc: std.mem.Allocator, opts: Options, writer: anytype) !void {
    var self = try Self.init(alloc, opts);
    try self.run();
    try writer.writeAll(self.output.items);
}

// ---------------------------------------------------------------------------
// Codegen type representation (a lowering of ast.TypeRef / types.Type)
// ---------------------------------------------------------------------------

const Ty = union(enum) {
    void,
    bool_,
    char_,
    int: IntTy,
    float: u16, // 32 or 64
    str,
    slice: *Ty,
    many_ptr: *Ty,
    array: ArrayTy,
    optional: *Ty,
    error_union: *Ty,
    ptr: PtrTy,
    raw_ptr: PtrTy,
    named: []const u8,
    /// A bare `uint32_t` error code (`error.NAME`, catch binding).
    error_code,
    null_ty,
    unknown,

    const IntTy = struct { bits: u16, signed: bool, alias: ?[]const u8 = null };
    const ArrayTy = struct { len: u64, elem: *Ty };
    const PtrTy = struct { child: *Ty, mutable: bool };
};

fn isVoid(t: Ty) bool {
    return switch (t) {
        .void => true,
        else => false,
    };
}

fn optInner(t: Ty) ?Ty {
    return switch (t) {
        .optional => |p| p.*,
        else => null,
    };
}

fn errInner(t: Ty) ?Ty {
    return switch (t) {
        .error_union => |p| p.*,
        else => null,
    };
}

fn isErrorUnion(t: Ty) bool {
    return switch (t) {
        .error_union => true,
        else => false,
    };
}

fn elemOf(t: Ty) ?Ty {
    return switch (t) {
        .slice => |p| p.*,
        .many_ptr => |p| p.*,
        .raw_ptr => |p| p.child.*,
        .array => |a| a.elem.*,
        .str => Ty{ .int = .{ .bits = 8, .signed = false } },
        else => null,
    };
}

fn isPtrLike(t: Ty) bool {
    return switch (t) {
        .ptr, .raw_ptr, .many_ptr => true,
        else => false,
    };
}

fn intCName(bits: u16, signed: bool) []const u8 {
    return switch (bits) {
        8 => if (signed) "int8_t" else "uint8_t",
        16 => if (signed) "int16_t" else "uint16_t",
        32 => if (signed) "int32_t" else "uint32_t",
        64 => if (signed) "int64_t" else "uint64_t",
        else => if (signed) "int64_t" else "uint64_t",
    };
}

fn i32Ty() Ty {
    return Ty{ .int = .{ .bits = 32, .signed = true } };
}
fn boolTy() Ty {
    return Ty.bool_;
}
fn usizeTy() Ty {
    return Ty{ .int = .{ .bits = 64, .signed = false, .alias = "size_t" } };
}
fn isizeTy() Ty {
    return Ty{ .int = .{ .bits = 64, .signed = true, .alias = "ptrdiff_t" } };
}

// ---------------------------------------------------------------------------
// Semantic table entries
// ---------------------------------------------------------------------------

const Buf = std.ArrayList(u8);

const ParamC = struct {
    name: []const u8,
    cname: []const u8,
    ty: Ty,
    is_self: bool,
};

const FnInfo = struct {
    decl: *const ast.FnDecl,
    module: []const u8,
    module_path: []const u8,
    c_name: []const u8 = "",
    ret: Ty,
    params: []ParamC,
    is_extern: bool,
    is_test: bool,
    is_method: bool = false,
    self_agg: ?[]const u8 = null,
};

const FieldC = struct {
    name: []const u8,
    ty: Ty,
};

const AggInfo = struct {
    decl: *const ast.StructDecl,
    name: []const u8, // simple name (or checker-mangled instance name)
    module: []const u8,
    c_name: []const u8,
    fields: []FieldC,
    methods: std.StringHashMap(*FnInfo),
    /// Deterministic method emission order (declaration order, then name-sorted
    /// leftovers for instantiations built from a Program method map).
    method_order: []const *FnInfo = &.{},
};

const VariantC = struct {
    name: []const u8,
    payload: ?Ty,
    tag: u32,
};

const EnumInfoC = struct {
    decl: ?*const ast.EnumDecl = null,
    name: []const u8,
    module: []const u8,
    c_name: []const u8,
    tag_c: []const u8,
    variants: []VariantC,

    fn variantIndex(self: *const EnumInfoC, name: []const u8) ?usize {
        for (self.variants, 0..) |v, i| {
            if (std.mem.eql(u8, v.name, name)) return i;
        }
        return null;
    }
};

const ConstInfoC = struct {
    decl: *const ast.ConstDecl,
    module: []const u8,
    name: []const u8,
    c_name: []const u8,
    ty: ?Ty,
};

const Local = struct {
    cname: []const u8,
    ty: Ty,
    mutable: bool,
};

const DeferEntry = struct {
    scope: u32,
    code: []const u8,
};

const ErrEntry = struct {
    code: u32,
    name: []const u8,
};

const Val = struct {
    text: []const u8,
    ty: Ty,
    /// true when `text` denotes a C lvalue we may take the address of
    /// (locals, field accesses, element accesses).
    lvalue: bool = false,
};

const CURRENT_MODULE_SEP = "\x00";

// ---------------------------------------------------------------------------
// Codegen driver
// ---------------------------------------------------------------------------

const Self = struct {
    alloc: std.mem.Allocator,
    opts: Options,
    program: ?*const types.Program,
    diags: ?*diag.DiagBag,
    output: Buf,

    // tables
    fn_by_mod: std.StringHashMap(*FnInfo),
    fn_by_name: std.StringHashMap(std.ArrayList(*FnInfo)),
    aggs: std.StringHashMap(*AggInfo),
    agg_order: std.ArrayList(*AggInfo),
    enums: std.StringHashMap(*EnumInfoC),
    enum_order: std.ArrayList(*EnumInfoC),
    consts: std.StringHashMap(*ConstInfoC),
    consts_by_name: std.StringHashMap(std.ArrayList(*ConstInfoC)),
    aliases: std.StringHashMap([]const u8), // "module\0alias" -> target module
    error_codes: std.StringHashMap(u32),
    error_list: std.ArrayList(ErrEntry),
    /// RFC-0004: mangled instantiation name -> generated FnInfo (codegen view).
    inst_fns: std.StringHashMap(*FnInfo),
    /// Dedup: mangled instantiations already emitted (one C function each).
    inst_emitted: std.StringHashMap(void),
    /// All C symbol names claimed so far (functions/methods/aggregates/enums/
    /// consts). Monomorphized clones get a `z_g_` prefix and a unique suffix
    /// when sanitize() would otherwise collide with a user symbol.
    used_c_names: std.StringHashMap(void),
    /// RFC-0005: generic aggregate/enum instances, keyed by checker-mangled name
    /// (e.g. "Box$i32"). Kept apart from user declarations so generic bases are
    /// never emitted unless instantiated.
    inst_aggs: std.StringHashMap(*AggInfo),
    inst_agg_order: std.ArrayList(*AggInfo),
    inst_enums: std.StringHashMap(*EnumInfoC),
    inst_enum_order: std.ArrayList(*EnumInfoC),
    inst_agg_done: std.StringHashMap(void),
    inst_enum_done: std.StringHashMap(void),
    next_error_code: u32 = 1,

    // emitted artefacts (assembled at the end, dependency ordered)
    units: std.ArrayList([]const u8),
    unit_names: std.StringHashMap(void),
    unit_in_progress: std.StringHashMap(void),
    agg_forward: std.ArrayList([]const u8), // names of aggregates for forward typedefs
    protos: std.ArrayList([]const u8),
    globals: std.ArrayList([]const u8),
    bodies: std.ArrayList([]const u8),

    // emission state
    cur_module: []const u8 = "",
    cur_module_path: []const u8 = "",
    cur_fn: ?*FnInfo = null,
    fn_ret: Ty = .unknown,
    self_ty: ?Ty = null,
    scopes: std.ArrayList(std.StringHashMap(Local)),
    defer_stack: std.ArrayList(DeferEntry),
    loop_bases: std.ArrayList(usize),
    scope_seq: u32 = 0,
    tmp_seq: u32 = 0,
    indent: u32 = 0,
    /// > 0 while lowering a block-level `try { ... }`: fallible calls are
    /// automatically propagated (docs §5/§6).
    auto_try_depth: u32 = 0,

    fn init(alloc: std.mem.Allocator, opts: Options) !Self {
        const self = Self{
            .alloc = alloc,
            .opts = opts,
            .program = opts.program,
            .diags = opts.diags,
            .output = Buf.init(alloc),
            .fn_by_mod = std.StringHashMap(*FnInfo).init(alloc),
            .fn_by_name = std.StringHashMap(std.ArrayList(*FnInfo)).init(alloc),
            .aggs = std.StringHashMap(*AggInfo).init(alloc),
            .agg_order = std.ArrayList(*AggInfo).init(alloc),
            .enums = std.StringHashMap(*EnumInfoC).init(alloc),
            .enum_order = std.ArrayList(*EnumInfoC).init(alloc),
            .consts = std.StringHashMap(*ConstInfoC).init(alloc),
            .consts_by_name = std.StringHashMap(std.ArrayList(*ConstInfoC)).init(alloc),
            .aliases = std.StringHashMap([]const u8).init(alloc),
            .error_codes = std.StringHashMap(u32).init(alloc),
            .error_list = std.ArrayList(ErrEntry).init(alloc),
            .inst_fns = std.StringHashMap(*FnInfo).init(alloc),
            .inst_emitted = std.StringHashMap(void).init(alloc),
            .used_c_names = std.StringHashMap(void).init(alloc),
            .inst_aggs = std.StringHashMap(*AggInfo).init(alloc),
            .inst_agg_order = std.ArrayList(*AggInfo).init(alloc),
            .inst_enums = std.StringHashMap(*EnumInfoC).init(alloc),
            .inst_enum_order = std.ArrayList(*EnumInfoC).init(alloc),
            .inst_agg_done = std.StringHashMap(void).init(alloc),
            .inst_enum_done = std.StringHashMap(void).init(alloc),
            .units = std.ArrayList([]const u8).init(alloc),
            .unit_names = std.StringHashMap(void).init(alloc),
            .unit_in_progress = std.StringHashMap(void).init(alloc),
            .agg_forward = std.ArrayList([]const u8).init(alloc),
            .protos = std.ArrayList([]const u8).init(alloc),
            .globals = std.ArrayList([]const u8).init(alloc),
            .bodies = std.ArrayList([]const u8).init(alloc),
            .scopes = std.ArrayList(std.StringHashMap(Local)).init(alloc),
            .defer_stack = std.ArrayList(DeferEntry).init(alloc),
            .loop_bases = std.ArrayList(usize).init(alloc),
        };
        return self;
    }

    // -- small helpers ------------------------------------------------------

    fn fmt(self: *Self, comptime f: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, f, args);
    }

    fn mk(self: *Self, t: Ty) !*Ty {
        const p = try self.alloc.create(Ty);
        p.* = t;
        return p;
    }

    fn line(self: *Self, buf: *Buf, comptime f: []const u8, args: anytype) !void {
        var i: u32 = 0;
        while (i < self.indent) : (i += 1) try buf.appendSlice("  ");
        try buf.writer().print(f, args);
        try buf.append('\n');
    }

    fn raw(self: *Self, buf: *Buf, text: []const u8) !void {
        _ = self;
        try buf.appendSlice(text);
    }

    fn writeIndentedCopy(self: *Self, buf: *Buf, text: []const u8) !void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |ln| {
            if (ln.len == 0) continue;
            var i: u32 = 0;
            while (i < self.indent) : (i += 1) try buf.appendSlice("  ");
            try buf.appendSlice(ln);
            try buf.append('\n');
        }
    }

    fn tmp(self: *Self, prefix: []const u8) ![]const u8 {
        self.tmp_seq += 1;
        return self.fmt("{s}{d}", .{ prefix, self.tmp_seq });
    }

    fn sourceOf(self: *Self, line_no: u32) !void {
        _ = self;
        _ = line_no;
    }

    fn emitLineDirective(self: *Self, buf: *Buf, line_no: u32) !void {
        try self.line(buf, "#line {d} \"{s}\"", .{ line_no, self.cur_module_path });
    }

    // -- diagnostics --------------------------------------------------------

    /// Report a codegen diagnostic and yield `error.CodegenFailed` as an
    /// error *value*, so both `!void` and `!Val` functions can `return` it.
    fn cgErr(self: *Self, code: []const u8, span: diag.Span, comptime f: []const u8, args: anytype) anyerror {
        if (self.diags) |d| {
            d.errf(code, span, f, args) catch {};
        }
        return error.CodegenFailed;
    }

    // -- C identifier mangling ---------------------------------------------

    fn sanitize(self: *Self, name: []const u8) ![]const u8 {
        var out = Buf.init(self.alloc);
        for (name) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                try out.append(ch);
            } else {
                try out.append('_');
            }
        }
        if (out.items.len == 0) try out.append('_');
        if (std.ascii.isDigit(out.items[0])) {
            var pref = Buf.init(self.alloc);
            try pref.append('_');
            try pref.appendSlice(out.items);
            out = pref;
        }
        return out.items;
    }

    fn cIdent(self: *Self, name: []const u8) ![]const u8 {
        const base = try self.sanitize(name);
        if (isCKeyword(base)) return self.fmt("{s}_z", .{base});
        return base;
    }

    fn lastPathComponent(self: *Self, name: []const u8) ![]const u8 {
        _ = self;
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |idx| return name[idx + 1 ..];
        return name;
    }

    fn sanitizeTypeName(self: *Self, name: []const u8) ![]const u8 {
        const last = try self.lastPathComponent(name);
        return self.sanitize(last);
    }

    // -- type mapping -------------------------------------------------------

    fn mangle(self: *Self, ty: Ty) ![]const u8 {
        return switch (ty) {
            .void => "void",
            .bool_ => "bool",
            .char_ => "char",
            .int => |i| if (i.alias) |a| try self.sanitize(a) else intCName(i.bits, i.signed),
            .float => |b| if (b == 32) "f32" else "f64",
            .str => "str",
            .slice => |e| try self.fmt("s_{s}", .{try self.mangle(e.*)}),
            .many_ptr => |e| try self.fmt("p_{s}", .{try self.mangle(e.*)}),
            .array => |a| try self.fmt("a{d}_{s}", .{ a.len, try self.mangle(a.elem.*) }),
            .optional => |e| try self.fmt("o_{s}", .{try self.mangle(e.*)}),
            .error_union => |e| try self.fmt("e_{s}", .{try self.mangle(e.*)}),
            .ptr => |p| try self.fmt("r_{s}", .{try self.mangle(p.child.*)}),
            .raw_ptr => |p| try self.fmt("rp_{s}", .{try self.mangle(p.child.*)}),
            .named => |n| try self.fmt("n_{s}", .{try self.sanitizeTypeName(n)}),
            .error_code => "errcode",
            .null_ty => "null",
            .unknown => "unk",
        };
    }

    fn cType(self: *Self, ty: Ty) anyerror![]const u8 {
        return switch (ty) {
            .void => "void",
            .bool_ => "bool",
            .char_ => "char",
            .int => |i| if (i.alias) |a| a else intCName(i.bits, i.signed),
            .float => |b| if (b == 32) "float" else "double",
            .str => "zstr",
            .slice => |e| self.ensureSlice(e),
            .many_ptr => |e| self.fmt("{s}*", .{try self.cType(e.*)}),
            .array => |a| self.ensureArray(a.len, a.elem),
            .optional => |e| self.ensureOptional(e),
            .error_union => |e| blk: {
                if (isVoid(e.*)) break :blk "uint32_t";
                break :blk self.ensureErrUnion(e);
            },
            .ptr => |p| self.fmt("{s}*", .{try self.cType(p.child.*)}),
            .raw_ptr => |p| self.fmt("{s}*", .{try self.cType(p.child.*)}),
            .named => |n| self.ensureNamed(n),
            .error_code => "uint32_t",
            .null_ty => "void*",
            .unknown => "int32_t",
        };
    }

    fn addUnit(self: *Self, name: []const u8, code: []const u8) !void {
        try self.units.append(code);
        try self.unit_names.put(try self.alloc.dupe(u8, name), {});
    }

    fn ensureSlice(self: *Self, elem: *Ty) ![]const u8 {
        const name = try self.fmt("zs_{s}", .{try self.mangle(elem.*)});
        if (self.unit_names.contains(name)) return name;
        const elem_c = try self.cType(elem.*);
        const code = try self.fmt("typedef struct {{ {s}* ptr; size_t len; }} {s};", .{ elem_c, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureArray(self: *Self, len: u64, elem: *Ty) ![]const u8 {
        const name = try self.fmt("za{d}_{s}", .{ len, try self.mangle(elem.*) });
        if (self.unit_names.contains(name)) return name;
        const elem_c = try self.cType(elem.*);
        const code = try self.fmt("typedef struct {{ {s} d[{d}]; }} {s};", .{ elem_c, len, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureOptional(self: *Self, inner: *Ty) ![]const u8 {
        const name = try self.fmt("zo_{s}", .{try self.mangle(inner.*)});
        if (self.unit_names.contains(name)) return name;
        const inner_c = try self.cType(inner.*);
        const code = try self.fmt("typedef struct {{ bool has; {s} val; }} {s};", .{ inner_c, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureErrUnion(self: *Self, inner: *Ty) ![]const u8 {
        const name = try self.fmt("ze_{s}", .{try self.mangle(inner.*)});
        if (self.unit_names.contains(name)) return name;
        const inner_c = try self.cType(inner.*);
        const code = try self.fmt("typedef struct {{ uint32_t err; {s} val; }} {s};", .{ inner_c, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureNamed(self: *Self, raw_name: []const u8) ![]const u8 {
        const last = try self.lastPathComponent(raw_name);
        if (self.inst_aggs.contains(last)) return self.ensureInstAgg(last);
        if (self.inst_enums.contains(last)) return self.ensureInstEnum(last);
        const san = try self.sanitize(last);
        if (isPrimitiveName(last)) {
            const t = try self.tyFromNamed(last, &.{});
            return self.cType(t);
        }
        const c_name = try self.fmt("z_{s}", .{san});
        if (self.unit_in_progress.contains(last)) return c_name; // pointer cycles use the forward typedef
        if (self.unit_names.contains(c_name)) return c_name;
        if (self.aggs.get(last)) |agg| {
            if (agg.decl.generics.len != 0) {
                return self.cgErr("E0901", .{}, "codegen: generic aggregate '{s}' needs a known instantiation (annotate the binding, e.g. `Box<i32>`)", .{last});
            }
            try self.unit_in_progress.put(try self.alloc.dupe(u8, last), {});
            var code = Buf.init(self.alloc);
            try code.writer().print("struct {s} {{\n", .{c_name});
            if (agg.fields.len == 0) {
                try code.writer().print("  char _z_pad;\n", .{});
            }
            for (agg.fields) |fld| {
                const fc = try self.cType(fld.ty);
                try code.writer().print("  {s} {s};\n", .{ fc, try self.cIdent(fld.name) });
            }
            try code.writer().print("}};", .{});
            try self.addUnit(c_name, code.items);
            _ = self.unit_in_progress.remove(last);
            return c_name;
        }
        if (self.enums.get(last)) |en| {
            try self.unit_in_progress.put(try self.alloc.dupe(u8, last), {});
            var code = Buf.init(self.alloc);
            try code.writer().print("typedef enum {{\n", .{});
            for (en.variants, 0..) |v, i| {
                try code.writer().print("  {s}_{s} = {d},\n", .{ en.c_name, try self.sanitize(v.name), i });
            }
            try code.writer().print("}} {s};\n", .{en.tag_c});
            try code.writer().print("typedef struct {{\n  {s} tag;\n", .{en.tag_c});
            var have_payload = false;
            for (en.variants) |v| {
                if (v.payload != null) have_payload = true;
            }
            if (have_payload) {
                try code.writer().print("  union {{\n", .{});
                for (en.variants) |v| {
                    if (v.payload) |pty| {
                        const pc = try self.cType(pty);
                        try code.writer().print("    {s} {s};\n", .{ pc, try self.cIdent(v.name) });
                    }
                }
                try code.writer().print("  }} u;\n", .{});
            }
            try code.writer().print("}} {s};", .{en.c_name});
            try self.addUnit(c_name, code.items);
            _ = self.unit_in_progress.remove(last);
            return c_name;
        }
        // Unknown user type: emit a forward typedef so the C compiler reports
        // a precise error at the use site instead of a parse error.
        const code = try self.fmt("typedef struct {s} {s};", .{ c_name, c_name });
        try self.addUnit(c_name, code);
        return c_name;
    }

    // -- ast.TypeRef -> Ty --------------------------------------------------

    /// Mirror of the checker's `mangleType`/`mangleName` for AST type refs, so
    /// `Box<i32>` in source (or a clone) resolves to the Program instance key
    /// `Box$i32`. Keep in sync with compiler/src/checker.zig.
    fn mangleRef(self: *Self, r: *const ast.TypeRef) anyerror![]const u8 {
        return switch (r.*) {
            .named => |n| blk: {
                var out: []const u8 = try self.alloc.dupe(u8, n.name);
                for (n.args) |a| {
                    out = try self.fmt("{s}${s}", .{ out, try self.mangleRef(a) });
                }
                break :blk out;
            },
            .slice => |e| self.fmt("slice_{s}", .{try self.mangleRef(e)}),
            .many_ptr => |e| self.fmt("mptr_{s}", .{try self.mangleRef(e)}),
            .array => |a| self.fmt("arr{d}_{s}", .{ a.len, try self.mangleRef(a.elem) }),
            .inferred_array => |e| self.fmt("arr_{s}", .{try self.mangleRef(e)}),
            .optional => |e| self.fmt("opt_{s}", .{try self.mangleRef(e)}),
            .error_union => |e| self.fmt("err_{s}", .{try self.mangleRef(e)}),
            // Error-set unions are not part of checker mangling yet; approximate.
            .error_set_union => |x| self.fmt("err_{s}", .{try self.mangleRef(x.payload)}),
            .ptr => |x| if (x.mutable)
                self.fmt("mutref_{s}", .{try self.mangleRef(x.child)})
            else
                self.fmt("ref_{s}", .{try self.mangleRef(x.child)}),
            .raw_ptr => |x| if (x.mutable)
                self.fmt("mutptr_{s}", .{try self.mangleRef(x.child)})
            else
                self.fmt("ptr_{s}", .{try self.mangleRef(x.child)}),
            .func => "fn",
        };
    }

    fn mangleRefNamed(self: *Self, name: []const u8, args: []const *ast.TypeRef) anyerror![]const u8 {
        var out: []const u8 = try self.alloc.dupe(u8, name);
        for (args) |a| {
            out = try self.fmt("{s}${s}", .{ out, try self.mangleRef(a) });
        }
        return out;
    }

    /// Does `name` denote a checker-mangled generic aggregate/enum instance?
    fn isInstTypeName(self: *Self, name: []const u8) bool {
        return self.inst_aggs.contains(name) or self.inst_enums.contains(name);
    }

    fn tyFromNamed(self: *Self, name: []const u8, args: []const *ast.TypeRef) !Ty {
        if (std.mem.eql(u8, name, "void")) return Ty.void;
        if (std.mem.eql(u8, name, "bool")) return Ty.bool_;
        if (std.mem.eql(u8, name, "char")) return Ty.char_;
        if (std.mem.eql(u8, name, "str")) return Ty.str;
        if (std.mem.eql(u8, name, "i8")) return Ty{ .int = .{ .bits = 8, .signed = true } };
        if (std.mem.eql(u8, name, "i16")) return Ty{ .int = .{ .bits = 16, .signed = true } };
        if (std.mem.eql(u8, name, "i32")) return i32Ty();
        if (std.mem.eql(u8, name, "i64")) return Ty{ .int = .{ .bits = 64, .signed = true } };
        if (std.mem.eql(u8, name, "u8")) return Ty{ .int = .{ .bits = 8, .signed = false } };
        if (std.mem.eql(u8, name, "u16")) return Ty{ .int = .{ .bits = 16, .signed = false } };
        if (std.mem.eql(u8, name, "u32")) return Ty{ .int = .{ .bits = 32, .signed = false } };
        if (std.mem.eql(u8, name, "u64")) return Ty{ .int = .{ .bits = 64, .signed = false } };
        if (std.mem.eql(u8, name, "isize")) return isizeTy();
        if (std.mem.eql(u8, name, "usize")) return usizeTy();
        if (std.mem.eql(u8, name, "f32")) return Ty{ .float = 32 };
        if (std.mem.eql(u8, name, "f64")) return Ty{ .float = 64 };
        if (std.mem.eql(u8, name, "Self")) return self.self_ty orelse Ty.unknown;
        // `dyn X` is rejected by the checker in M1 (§14); keep a named placeholder.
        if (std.mem.eql(u8, name, "_")) return Ty.unknown;
        // RFC-0005: `Box<i32>` / `Pair<i32, str>` / `Box<Box<i32>>` map to the
        // checker-mangled instance name stored in Program.aggregates/enums.
        if (args.len != 0) {
            const mangled = try self.mangleRefNamed(name, args);
            if (self.program) |p| {
                if (p.aggregates.contains(mangled) or p.enums.contains(mangled)) {
                    return Ty{ .named = mangled };
                }
            }
            // Generic base without a resolvable instance: callers emit E0901.
            return Ty{ .named = try self.alloc.dupe(u8, name) };
        }
        return Ty{ .named = try self.alloc.dupe(u8, name) };
    }

    fn tyFromRef(self: *Self, r: *const ast.TypeRef) anyerror!Ty {
        return switch (r.*) {
            .named => |n| self.tyFromNamed(n.name, n.args),
            .slice => |e| Ty{ .slice = try self.mk(try self.tyFromRef(e)) },
            .many_ptr => |e| Ty{ .many_ptr = try self.mk(try self.tyFromRef(e)) },
            .array => |a| Ty{ .array = .{ .len = a.len, .elem = try self.mk(try self.tyFromRef(a.elem)) } },
            .inferred_array => |e| Ty{ .slice = try self.mk(try self.tyFromRef(e)) },
            .optional => |e| Ty{ .optional = try self.mk(try self.tyFromRef(e)) },
            .error_union => |e| Ty{ .error_union = try self.mk(try self.tyFromRef(e)) },
            // RFC-0002 §C: `Set!T` and `!T` share the same C ABI (zerr_T / uint32_t).
            .error_set_union => |e| Ty{ .error_union = try self.mk(try self.tyFromRef(e.payload)) },
            .ptr => |p| Ty{ .ptr = .{ .child = try self.mk(try self.tyFromRef(p.child)), .mutable = p.mutable } },
            .raw_ptr => |p| Ty{ .raw_ptr = .{ .child = try self.mk(try self.tyFromRef(p.child)), .mutable = p.mutable } },
            .func => |f| blk: {
                _ = f;
                break :blk Ty.unknown;
            },
        };
    }

    fn tyFromTypeId(self: *Self, id: types.TypeId) anyerror!Ty {
        const p = self.program orelse return Ty.unknown;
        if (id == types.unknown_type) return Ty.unknown;
        const t = p.types.get(id);
        return switch (t) {
            .unknown => Ty.unknown,
            .void => Ty.void,
            .bool_ => Ty.bool_,
            .char_ => Ty.char_,
            .int => |i| Ty{ .int = .{ .bits = i.bits, .signed = i.signed } },
            .float => |f| Ty{ .float = f.bits },
            .str => Ty.str,
            .slice => |e| Ty{ .slice = try self.mk(try self.tyFromTypeId(e)) },
            .many_ptr => |e| Ty{ .many_ptr = try self.mk(try self.tyFromTypeId(e)) },
            .array => |a| Ty{ .array = .{ .len = a.len, .elem = try self.mk(try self.tyFromTypeId(a.elem)) } },
            .optional => |e| Ty{ .optional = try self.mk(try self.tyFromTypeId(e)) },
            .error_union => |e| Ty{ .error_union = try self.mk(try self.tyFromTypeId(e)) },
            .ptr => |pp| Ty{ .ptr = .{ .child = try self.mk(try self.tyFromTypeId(pp.child)), .mutable = pp.mutable } },
            .raw_ptr => |pp| Ty{ .raw_ptr = .{ .child = try self.mk(try self.tyFromTypeId(pp.child)), .mutable = pp.mutable } },
            .named => |n| self.tyFromNamed(n, &.{}),
            .func => Ty.unknown,
            .comptime_int => i32Ty(),
            .comptime_float => Ty{ .float = 64 },
            .null_type => Ty.null_ty,
        };
    }

    fn programTy(self: *Self, e: *const ast.Expr) ?Ty {
        const p = self.program orelse return null;
        const id = p.typeOf(e);
        if (id == types.unknown_type) return null;
        return self.tyFromTypeId(id) catch null;
    }


    // =========================================================================
    // Driver
    // =========================================================================

    fn run(self: *Self) !void {
        if (self.opts.modules.len == 0) {
            return self.cgErr("E0901", .{}, "codegen: no compilation units", .{});
        }
        try self.buildTables();
        try self.genAll();
        try self.assemble();
    }

    fn buildTables(self: *Self) !void {
        try self.initErrorCodes();
        // Pass 1: collect declarations (functions, aggregates, enums, consts).
        for (self.opts.modules) |m| {
            self.cur_module = m.name;
            self.cur_module_path = m.path;
            try self.collectModule(m);
            try self.collectAliases(m);
        }
        // Pass 2: impl blocks attach methods to their target aggregate.
        for (self.opts.modules) |m| {
            self.cur_module = m.name;
            self.cur_module_path = m.path;
            for (m.file.items) |item| {
                switch (item) {
                    .impl_decl => |impl| try self.attachImpl(impl),
                    else => {},
                }
            }
        }
        // Pass 3: deterministic, readable C names.
        try self.finalizeFnNames();
        try self.registerUsedNames();
        try self.registerInstantiations();
        for (self.agg_order.items) |agg| {
            if (agg.decl.generics.len != 0) continue; // RFC-0005: generic base has no C symbol
            try self.agg_forward.append(agg.c_name);
        }
        // Collect every `error.NAME` literal from all modules, then sort codes.
        for (self.opts.modules) |m| {
            for (m.file.items) |item| try self.scanItemErrors(item);
        }
        std.mem.sort(ErrEntry, self.error_list.items, {}, struct {
            fn lt(_: void, a: ErrEntry, b: ErrEntry) bool {
                return a.code < b.code;
            }
        }.lt);
    }

    fn collectModule(self: *Self, m: ModuleInput) !void {
        for (m.file.items) |item| {
            switch (item) {
                .fn_decl => |fd| {
                    const info = try self.makeFn(m, fd, false, null);
                    try self.addTopFn(info);
                },
                .struct_decl => |sd| {
                    const agg = try self.makeAgg(m, sd);
                    for (sd.methods) |md| {
                        const info = try self.makeFn(m, md, true, agg.name);
                        try agg.methods.put(try self.alloc.dupe(u8, md.name), info);
                    }
                },
                .enum_decl => |ed| {
                    _ = try self.makeEnum(m, ed);
                },
                .interface_decl => |_| {},
                .impl_decl => |_| {}, // attached in pass 2
                .const_decl => |cd| {
                    try self.addConst(m, cd);
                },
                // RFC-0002: error-set declarations produce no C code; their
                // variant codes are registered via Program.error_names (and
                // defensively interned in scanItemErrors).
                .error_set_decl => |_| {},
            }
        }
    }

    fn collectAliases(self: *Self, m: ModuleInput) !void {
        for (m.file.imports) |imp| {
            const alias = imp.alias orelse try self.lastPathComponent(imp.module);
            const key = try self.fmt("{s}\x00{s}", .{ m.name, alias });
            try self.aliases.put(key, imp.module);
        }
    }

    fn addTopFn(self: *Self, info: *FnInfo) !void {
        const key = try self.fmt("{s}\x00{s}", .{ info.module, info.decl.name });
        try self.fn_by_mod.put(key, info);
        if (self.fn_by_name.getPtr(info.decl.name)) |list| {
            try list.append(info);
        } else {
            var list = std.ArrayList(*FnInfo).init(self.alloc);
            try list.append(info);
            try self.fn_by_name.put(try self.alloc.dupe(u8, info.decl.name), list);
        }
    }

    fn makeFn(self: *Self, m: ModuleInput, fd: *const ast.FnDecl, is_method: bool, self_agg: ?[]const u8) !*FnInfo {
        const info = try self.alloc.create(FnInfo);
        const ret: Ty = if (fd.ret) |r| try self.tyFromRef(r) else Ty.void;
        var params = std.ArrayList(ParamC).init(self.alloc);
        for (fd.params) |prm| {
            const pty = try self.tyFromRef(prm.ty);
            const cname = if (prm.is_self) "self" else try self.cIdent(prm.name);
            try params.append(.{
                .name = prm.name,
                .cname = cname,
                .ty = pty,
                .is_self = prm.is_self,
            });
        }
        info.* = .{
            .decl = fd,
            .module = m.name,
            .module_path = m.path,
            .ret = ret,
            .params = params.items,
            .is_extern = fd.is_extern,
            .is_test = fd.hasAttr("test"),
            .is_method = is_method,
            .self_agg = self_agg,
            .c_name = "",
        };
        return info;
    }

    fn makeAgg(self: *Self, m: ModuleInput, sd: *const ast.StructDecl) !*AggInfo {
        const name = try self.alloc.dupe(u8, try self.lastPathComponent(sd.name));
        if (self.aggs.get(name)) |existing| return existing;
        const agg = try self.alloc.create(AggInfo);
        var fields = std.ArrayList(FieldC).init(self.alloc);
        for (sd.fields) |fld| {
            try fields.append(.{ .name = fld.name, .ty = try self.tyFromRef(fld.ty) });
        }
        const c_name = try self.fmt("z_{s}", .{try self.sanitize(name)});
        agg.* = .{
            .decl = sd,
            .name = name,
            .module = m.name,
            .c_name = c_name,
            .fields = fields.items,
            .methods = std.StringHashMap(*FnInfo).init(self.alloc),
            .method_order = &.{},
        };
        try self.aggs.put(name, agg);
        try self.agg_order.append(agg);
        return agg;
    }

    fn makeEnum(self: *Self, m: ModuleInput, ed: *const ast.EnumDecl) !*EnumInfoC {
        const name = try self.alloc.dupe(u8, try self.lastPathComponent(ed.name));
        if (self.enums.get(name)) |existing| return existing;
        const en = try self.alloc.create(EnumInfoC);
        var variants = std.ArrayList(VariantC).init(self.alloc);
        for (ed.variants, 0..) |v, i| {
            try variants.append(.{
                .name = v.name,
                .payload = if (v.payload) |pty| try self.tyFromRef(pty) else null,
                .tag = @intCast(i),
            });
        }
        const c_name = try self.fmt("z_{s}", .{try self.sanitize(name)});
        en.* = .{
            .decl = ed,
            .name = name,
            .module = m.name,
            .c_name = c_name,
            .tag_c = try self.fmt("{s}_tag", .{c_name}),
            .variants = variants.items,
        };
        try self.enums.put(name, en);
        try self.enum_order.append(en);
        return en;
    }

    fn addConst(self: *Self, m: ModuleInput, cd: *const ast.ConstDecl) !void {
        const info = try self.alloc.create(ConstInfoC);
        const ty: ?Ty = if (cd.ty) |tr| try self.tyFromRef(tr) else null;
        info.* = .{
            .decl = cd,
            .module = m.name,
            .name = cd.name,
            .c_name = try self.fmt("zconst_{s}_{s}", .{ try self.sanitize(m.name), try self.sanitize(cd.name) }),
            .ty = ty,
        };
        const key = try self.fmt("{s}\x00{s}", .{ m.name, cd.name });
        try self.consts.put(key, info);
        if (self.consts_by_name.getPtr(cd.name)) |list| {
            try list.append(info);
        } else {
            var list = std.ArrayList(*ConstInfoC).init(self.alloc);
            try list.append(info);
            try self.consts_by_name.put(try self.alloc.dupe(u8, cd.name), list);
        }
    }

    fn attachImpl(self: *Self, impl: *const ast.ImplDecl) !void {
        const target = try self.lastPathComponent(impl.target);
        const agg = self.aggs.get(target) orelse return;
        for (impl.methods) |md| {
            const info = try self.makeFn(self.opts.modules[0], md, true, agg.name);
            // find the module that declared the impl so #line paths are right
            for (self.opts.modules) |m| {
                for (m.file.items) |it| switch (it) {
                    .impl_decl => |x| if (x == impl) {
                        info.module = m.name;
                        info.module_path = m.path;
                    },
                    else => {},
                };
            }
            try agg.methods.put(try self.alloc.dupe(u8, md.name), info);
        }
    }

    fn finalizeFnNames(self: *Self) !void {
        var counts = std.StringHashMap(u32).init(self.alloc);
        var it = self.fn_by_name.iterator();
        while (it.next()) |entry| {
            try counts.put(entry.key_ptr.*, @intCast(entry.value_ptr.items.len));
        }
        var fit = self.fn_by_mod.iterator();
        while (fit.next()) |entry| {
            const info = entry.value_ptr.*;
            if (info.is_extern) {
                info.c_name = try self.alloc.dupe(u8, try self.lastPathComponent(info.decl.name));
                continue;
            }
            if (info.is_method) {
                const agg_name = info.self_agg orelse "anon";
                info.c_name = try self.fmt("z_{s}_{s}", .{
                    try self.sanitize(agg_name),
                    try self.sanitize(info.decl.name),
                });
                continue;
            }
            const unique = (counts.get(info.decl.name) orelse 0) <= 1;
            if (unique) {
                info.c_name = try self.fmt("z_{s}", .{try self.sanitize(info.decl.name)});
            } else {
                info.c_name = try self.fmt("z_{s}_{s}", .{
                    try self.sanitize(info.module),
                    try self.sanitize(info.decl.name),
                });
            }
        }
        // Methods created in pass 2 also need names.
        for (self.agg_order.items) |agg| {
            var mit = agg.methods.iterator();
            while (mit.next()) |entry| {
                const info = entry.value_ptr.*;
                if (info.c_name.len == 0) {
                    info.c_name = try self.fmt("z_{s}_{s}", .{
                        try self.sanitize(agg.name),
                        try self.sanitize(info.decl.name),
                    });
                }
            }
        }
    }

    // -- error codes --------------------------------------------------------

    fn initErrorCodes(self: *Self) !void {
        if (self.program) |p| {
            var it = p.error_names.iterator();
            var max: u32 = 0;
            while (it.next()) |entry| {
                const code = entry.value_ptr.*;
                try self.error_list.append(.{ .code = code, .name = entry.key_ptr.* });
                if (code > max) max = code;
            }
            std.mem.sort(ErrEntry, self.error_list.items, {}, struct {
                fn lt(_: void, a: ErrEntry, b: ErrEntry) bool {
                    return a.code < b.code;
                }
            }.lt);
            for (self.error_list.items) |e| {
                try self.error_codes.put(e.name, e.code);
            }
            self.next_error_code = max + 1;
        }
    }

    fn internError(self: *Self, name: []const u8) !u32 {
        if (self.error_codes.get(name)) |code| return code;
        const code = self.next_error_code;
        self.next_error_code += 1;
        try self.error_codes.put(try self.alloc.dupe(u8, name), code);
        try self.error_list.append(.{ .code = code, .name = try self.alloc.dupe(u8, name) });
        return code;
    }

    fn errorCodeOf(self: *Self, name: []const u8) !u32 {
        return self.internError(name);
    }

    fn scanItemErrors(self: *Self, item: ast.Item) anyerror!void {
        switch (item) {
            .fn_decl => |fd| try self.scanFnErrors(fd),
            .struct_decl => |sd| {
                for (sd.fields) |_| {}
                for (sd.methods) |md| try self.scanFnErrors(md);
            },
            .enum_decl => |_| {},
            .interface_decl => |id| {
                for (id.methods) |md| try self.scanFnErrors(md);
            },
            .impl_decl => |impl| {
                for (impl.methods) |md| try self.scanFnErrors(md);
            },
            .const_decl => |cd| try self.scanExprErrors(cd.value),
            .error_set_decl => |esd| {
                for (esd.variants) |v| {
                    _ = try self.internError(v.name);
                }
            },
        }
    }

    fn scanFnErrors(self: *Self, fd: *const ast.FnDecl) anyerror!void {
        if (fd.body) |b| try self.scanBlockErrors(b);
    }

    fn scanBlockErrors(self: *Self, b: *const ast.Block) anyerror!void {
        for (b.stmts) |s| try self.scanStmtErrors(s);
        if (b.tail) |t| try self.scanExprErrors(t);
    }

    fn scanStmtErrors(self: *Self, s: *const ast.Stmt) anyerror!void {
        switch (s.*) {
            .let_decl => |x| if (x.init) |i| try self.scanExprErrors(i),
            .expr_stmt => |x| try self.scanExprErrors(x.expr),
            .assign => |x| {
                try self.scanExprErrors(x.target);
                try self.scanExprErrors(x.value);
            },
            .return_stmt => |x| if (x.value) |v| try self.scanExprErrors(v),
            .break_stmt, .continue_stmt => {},
            .defer_stmt => |x| try self.scanStmtErrors(x.body),
            .while_stmt => |x| {
                try self.scanExprErrors(x.cond);
                try self.scanBlockErrors(x.body);
            },
            .for_stmt => |x| {
                try self.scanExprErrors(x.iter);
                try self.scanBlockErrors(x.body);
            },
            .block_stmt => |x| try self.scanBlockErrors(x.block),
        }
    }

    fn scanExprErrors(self: *Self, e: *const ast.Expr) anyerror!void {
        switch (e.*) {
            .ident => |x| {
                if (std.mem.startsWith(u8, x.name, "error.")) {
                    _ = try self.internError(x.name["error.".len..]);
                }
            },
            .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .null_lit, .self_ref => {},
            .field => |x| try self.scanExprErrors(x.obj),
            .index => |x| {
                try self.scanExprErrors(x.obj);
                try self.scanExprErrors(x.index);
            },
            .slice_expr => |x| {
                try self.scanExprErrors(x.obj);
                if (x.start) |v| try self.scanExprErrors(v);
                if (x.end) |v| try self.scanExprErrors(v);
            },
            .call => |x| {
                try self.scanExprErrors(x.callee);
                for (x.args) |a| try self.scanExprErrors(a);
            },
            .unary => |x| try self.scanExprErrors(x.operand),
            .binary => |x| {
                try self.scanExprErrors(x.lhs);
                try self.scanExprErrors(x.rhs);
            },
            .struct_init => |x| for (x.fields) |f| try self.scanExprErrors(f.value),
            .array_lit => |x| for (x.elems) |el| try self.scanExprErrors(el),
            .enum_lit => |x| if (x.payload) |v| try self.scanExprErrors(v),
            .cast => |x| try self.scanExprErrors(x.operand),
            .try_expr => |x| try self.scanExprErrors(x.operand),
            .try_block => |x| try self.scanBlockErrors(x.block),
            .catch_expr => |x| {
                try self.scanExprErrors(x.operand);
                try self.scanExprErrors(x.handler);
            },
            .orelse_expr => |x| {
                try self.scanExprErrors(x.operand);
                try self.scanExprErrors(x.fallback);
            },
            .unwrap => |x| try self.scanExprErrors(x.operand),
            .builtin => |x| for (x.args) |a| try self.scanExprErrors(a),
            .if_expr => |x| {
                for (x.branches) |br| {
                    try self.scanExprErrors(br.cond);
                    try self.scanBlockErrors(br.then);
                }
                if (x.else_block) |eb| try self.scanBlockErrors(eb);
            },
            .match_expr => |x| {
                try self.scanExprErrors(x.subject);
                for (x.arms) |arm| try self.scanBlockErrors(arm.body);
            },
            .block => |x| try self.scanBlockErrors(x),
            .unsafe_block => |x| try self.scanBlockErrors(x.block),
        }
    }

    // -- resolution ---------------------------------------------------------

    fn pushScope(self: *Self) !void {
        try self.scopes.append(std.StringHashMap(Local).init(self.alloc));
    }

    fn popScope(self: *Self) void {
        _ = self.scopes.pop();
    }

    fn registerLocal(self: *Self, name: []const u8, cname: []const u8, ty: Ty, mutable: bool) !void {
        if (self.scopes.items.len == 0) try self.pushScope();
        const top = &self.scopes.items[self.scopes.items.len - 1];
        try top.put(try self.alloc.dupe(u8, name), .{ .cname = cname, .ty = ty, .mutable = mutable });
    }

    fn lookupLocal(self: *Self, name: []const u8) ?Local {
        var i: usize = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |loc| return loc;
        }
        return null;
    }

    fn resolveFn(self: *Self, module: []const u8, name: []const u8) ?*FnInfo {
        const key = std.fmt.allocPrint(self.alloc, "{s}\x00{s}", .{ module, name }) catch return null;
        if (self.fn_by_mod.get(key)) |f| return f;
        if (self.fn_by_name.get(name)) |list| {
            for (list.items) |f| {
                if (std.mem.eql(u8, f.module, module)) return f;
            }
            if (list.items.len == 1) return list.items[0];
        }
        return null;
    }

    fn resolveModuleFn(self: *Self, module: []const u8, name: []const u8) ?*FnInfo {
        const key = std.fmt.allocPrint(self.alloc, "{s}\x00{s}", .{ module, name }) catch return null;
        return self.fn_by_mod.get(key);
    }

    fn resolveAlias(self: *Self, module: []const u8, alias: []const u8) ?[]const u8 {
        const key = std.fmt.allocPrint(self.alloc, "{s}\x00{s}", .{ module, alias }) catch return null;
        return self.aliases.get(key);
    }

    fn resolveConst(self: *Self, module: []const u8, name: []const u8) ?*ConstInfoC {
        const key = std.fmt.allocPrint(self.alloc, "{s}\x00{s}", .{ module, name }) catch return null;
        if (self.consts.get(key)) |c| return c;
        if (self.consts_by_name.get(name)) |list| {
            for (list.items) |c| {
                if (std.mem.eql(u8, c.module, module)) return c;
            }
            if (list.items.len == 1) return list.items[0];
        }
        return null;
    }

    fn aggForTy(self: *Self, ty: Ty) ?*AggInfo {
        return switch (ty) {
            .named => |n| blk: {
                if (self.inst_aggs.get(n)) |a| break :blk a;
                const last = self.lastPathComponent(n) catch break :blk null;
                break :blk self.aggs.get(last) orelse self.inst_aggs.get(last);
            },
            else => null,
        };
    }

    fn enumForTy(self: *Self, ty: Ty) ?*EnumInfoC {
        return switch (ty) {
            .named => |n| blk: {
                if (self.inst_enums.get(n)) |e| break :blk e;
                const last = self.lastPathComponent(n) catch break :blk null;
                break :blk self.enums.get(last) orelse self.inst_enums.get(last);
            },
            else => null,
        };
    }

    fn resolveMethod(self: *Self, ty: Ty, name: []const u8) ?*FnInfo {
        const agg = self.aggForTy(ty) orelse return null;
        return agg.methods.get(name);
    }

    fn findEnumByVariant(self: *Self, name: []const u8) ?*EnumInfoC {
        for (self.enum_order.items) |en| {
            if (en.decl != null and en.decl.?.generics.len != 0) continue; // generic base: needs an instance
            if (en.variantIndex(name) != null) return en;
        }
        for (self.inst_enum_order.items) |en| {
            if (en.variantIndex(name) != null) return en;
        }
        return null;
    }

    fn fieldOf(self: *Self, agg: *AggInfo, name: []const u8) ?FieldC {
        _ = self;
        for (agg.fields) |f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    // -- syntactic type inference (fallback when the checker is unavailable) --

    fn inferBlockTy(self: *Self, b: *const ast.Block) anyerror!Ty {
        if (b.tail) |t| return self.inferExprTy(t, null);
        return Ty.void;
    }

    fn inferCallTy(self: *Self, callee: *const ast.Expr, args: []const *ast.Expr) anyerror!Ty {
        switch (callee.*) {
            .ident => |x| {
                if (self.resolveFn(self.cur_module, x.name)) |f| return f.ret;
                if (self.lookupLocal(x.name)) |loc| {
                    _ = loc;
                }
                return Ty.unknown;
            },
            .field => |x| {
                if (x.obj.* == .ident) {
                    const obj_ident = x.obj.ident;
                    if (self.lookupLocal(obj_ident.name) == null) {
                        if (self.resolveAlias(self.cur_module, obj_ident.name)) |target| {
                            if (self.resolveModuleFn(target, x.name)) |f| return f.ret;
                        }
                        if (self.resolveConst(self.cur_module, obj_ident.name)) |c| {
                            if (c.ty) |t| {
                                if (self.resolveMethod(t, x.name)) |f| return f.ret;
                            }
                        }
                    }
                }
                const obj_ty = try self.inferExprTy(x.obj, null);
                if (self.resolveMethod(obj_ty, x.name)) |f| return f.ret;
                return Ty.unknown;
            },
            else => {
                _ = args;
                return Ty.unknown;
            },
        }
    }

    fn inferExprTy(self: *Self, e: *const ast.Expr, expect: ?Ty) anyerror!Ty {
        if (self.programTy(e)) |t| return t;
        if (self.lookupLocalExprTy(e)) |t| return t;
        return switch (e.*) {
            .int_lit => if (expect) |x| (if (isIntLike(x)) x else i32Ty()) else i32Ty(),
            .float_lit => if (expect) |x| (if (isFloatLike(x)) x else Ty{ .float = 64 }) else Ty{ .float = 64 },
            .string_lit => Ty.str,
            .char_lit => Ty.char_,
            .bool_lit => Ty.bool_,
            .null_lit => expect orelse Ty.null_ty,
            .self_ref => self.self_ty orelse Ty.unknown,
            .ident => |x| blk: {
                if (std.mem.startsWith(u8, x.name, "error.")) break :blk Ty.error_code;
                if (self.resolveConst(self.cur_module, x.name)) |c| {
                    if (c.ty) |t| break :blk t;
                    break :blk self.inferExprTy(c.decl.value, null) catch Ty.unknown;
                }
                break :blk Ty.unknown;
            },
            .field => |x| blk: {
                if (x.obj.* == .ident) {
                    const obj_ident = x.obj.ident;
                    if (self.lookupLocal(obj_ident.name) == null) {
                        if (self.resolveAlias(self.cur_module, obj_ident.name)) |target| {
                            if (self.resolveConst(target, x.name)) |c| {
                                if (c.ty) |t| break :blk t;
                            }
                        }
                    }
                }
                const obj_ty = try self.inferExprTy(x.obj, null);
                if (self.aggForTy(obj_ty)) |agg| {
                    if (self.fieldOf(agg, x.name)) |f| break :blk f.ty;
                }
                break :blk Ty.unknown;
            },
            .index => |x| blk: {
                const obj_ty = try self.inferExprTy(x.obj, null);
                break :blk elemOf(obj_ty) orelse Ty.unknown;
            },
            .slice_expr => |x| try self.inferExprTy(x.obj, null),
            .call => |x| self.inferCallTy(x.callee, x.args),
            .unary => |x| blk: {
                const op_ty = try self.inferExprTy(x.operand, null);
                break :blk switch (x.op) {
                    .not => Ty.bool_,
                    .deref => switch (op_ty) {
                        .ptr => |p| p.child.*,
                        .raw_ptr => |p| p.child.*,
                        .many_ptr => |p| p.*,
                        else => Ty.unknown,
                    },
                    .addr_of => Ty{ .ptr = .{ .child = try self.mk(op_ty), .mutable = false } },
                    .addr_of_mut => Ty{ .ptr = .{ .child = try self.mk(op_ty), .mutable = true } },
                    else => op_ty,
                };
            },
            .binary => |x| blk: {
                const lhs_ty = try self.inferExprTy(x.lhs, null);
                break :blk switch (x.op) {
                    .eq, .ne, .lt, .le, .gt, .ge, .and_, .or_ => Ty.bool_,
                    .shl, .shr, .bit_and, .bit_or, .bit_xor => lhs_ty,
                    else => if (isUnknown(lhs_ty)) try self.inferExprTy(x.rhs, null) else lhs_ty,
                };
            },
            .struct_init => |x| Ty{ .named = x.type_name },
            .array_lit => |x| blk: {
                const elem_ty = if (x.ty) |tr| switch (tr.*) {
                    .array => |a| try self.tyFromRef(a.elem),
                    .inferred_array => |el| try self.tyFromRef(el),
                    else => try self.tyFromRef(tr),
                } else Ty.unknown;
                break :blk Ty{ .array = .{ .len = @intCast(x.elems.len), .elem = try self.mk(elem_ty) } };
            },
            .enum_lit => |x| blk: {
                if (expect) |ex| {
                    if (self.enumForTy(ex) != null) break :blk ex;
                }
                if (self.enumForTy(Ty{ .named = x.name })) |_| break :blk Ty{ .named = x.name };
                if (self.findEnumByVariant(x.name)) |en| break :blk Ty{ .named = en.name };
                break :blk Ty.unknown;
            },
            .cast => |x| try self.tyFromRef(x.ty),
            .try_expr => |x| blk: {
                const oty = try self.inferExprTy(x.operand, null);
                break :blk errInner(oty) orelse Ty.unknown;
            },
            .try_block => |x| self.inferBlockTy(x.block),
            .catch_expr => |x| blk: {
                const oty = try self.inferExprTy(x.operand, null);
                const inner = errInner(oty) orelse Ty.unknown;
                if (!isVoid(inner)) break :blk inner;
                break :blk self.inferExprTy(x.handler, expect) catch inner;
            },
            .orelse_expr => |x| blk: {
                const oty = try self.inferExprTy(x.operand, null);
                break :blk optInner(oty) orelse try self.inferExprTy(x.fallback, expect);
            },
            .unwrap => |x| blk: {
                const oty = try self.inferExprTy(x.operand, null);
                break :blk optInner(oty) orelse Ty.unknown;
            },
            .builtin => |x| self.inferBuiltinTy(x.name),
            .if_expr => |x| if (x.branches.len > 0) self.inferBlockTy(x.branches[0].then) else Ty.void,
            .match_expr => |x| if (x.arms.len > 0) self.inferBlockTy(x.arms[0].body) else Ty.void,
            .block => |x| self.inferBlockTy(x),
            .unsafe_block => |x| self.inferBlockTy(x.block),
        };
    }

    fn lookupLocalExprTy(self: *Self, e: *const ast.Expr) ?Ty {
        switch (e.*) {
            .ident => |x| if (self.lookupLocal(x.name)) |loc| return loc.ty,
            else => {},
        }
        return null;
    }

    fn inferBuiltinTy(self: *Self, name: []const u8) anyerror!Ty {
        if (std.mem.eql(u8, name, "@len")) return usizeTy();
        if (std.mem.eql(u8, name, "@sizeOf")) return usizeTy();
        if (std.mem.eql(u8, name, "@alloc")) {
            const u8ty = Ty{ .int = .{ .bits = 8, .signed = false } };
            return Ty{ .error_union = try self.mk(Ty{ .many_ptr = try self.mk(u8ty) }) };
        }
        return Ty.void;
    }

    // -- RFC-0005: generic aggregates/enums ---------------------------------

    fn modulePathOf(self: *Self, module: []const u8) []const u8 {
        for (self.opts.modules) |m| {
            if (std.mem.eql(u8, m.name, module)) return m.path;
        }
        return self.opts.modules[0].path;
    }

    /// Deterministic method name ordering: declaration order first, then any
    /// Program-only methods (e.g. impl blocks) sorted by name.
    fn sortedMethodNames(self: *Self, methods: *const std.StringHashMap(*const ast.FnDecl), decl: *const ast.StructDecl) ![]const []const u8 {
        var names = std.ArrayList([]const u8).init(self.alloc);
        for (decl.methods) |md| {
            if (methods.contains(md.name)) try names.append(md.name);
        }
        var missing = std.ArrayList([]const u8).init(self.alloc);
        var it = methods.iterator();
        while (it.next()) |entry| {
            var known = false;
            for (names.items) |n| {
                if (std.mem.eql(u8, n, entry.key_ptr.*)) known = true;
            }
            if (!known) try missing.append(entry.key_ptr.*);
        }
        std.mem.sort([]const u8, missing.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        try names.appendSlice(missing.items);
        return names.items;
    }

    fn registerInstantiations(self: *Self) !void {
        const p = self.program orelse return;
        for (p.instantiations.items) |*inst| {
            if (inst.kind != .aggregate) continue;
            if (self.inst_aggs.contains(inst.mangled) or self.inst_enums.contains(inst.mangled)) continue;
            if (p.aggregates.get(inst.mangled)) |ai| {
                try self.makeInstAgg(inst, ai);
            } else if (p.enums.get(inst.mangled)) |ei| {
                try self.makeInstEnum(inst, ei);
            }
            // Aggregates without Program metadata are reported explicitly when
            // referenced (ensureInstAgg / struct init).
        }
    }

    fn makeInstAgg(self: *Self, inst: *const types.Instantiation, ai: *types.AggregateInfo) !void {
        const base = self.aggs.get(try self.lastPathComponent(inst.base_name));
        const decl: *const ast.StructDecl = if (inst.struct_decl) |sd|
            sd
        else if (base) |b|
            b.decl
        else
            return self.cgErr("E0901", .{}, "codegen: aggregate instantiation '{s}' has no declaration", .{inst.mangled});
        const agg = try self.alloc.create(AggInfo);
        var fields = std.ArrayList(FieldC).init(self.alloc);
        for (ai.fields) |fi| {
            try fields.append(.{ .name = fi.name, .ty = try self.tyFromTypeId(fi.ty) });
        }
        const c_name = try self.uniqueCName(try self.fmt("z_g_{s}", .{try self.sanitize(inst.mangled)}));
        const module_name = if (base) |b| b.module else self.opts.modules[0].name;
        const module_path = self.modulePathOf(module_name);
        agg.* = .{
            .decl = decl,
            .name = try self.alloc.dupe(u8, inst.mangled),
            .module = module_name,
            .c_name = c_name,
            .fields = fields.items,
            .methods = std.StringHashMap(*FnInfo).init(self.alloc),
            .method_order = &.{},
        };
        try self.inst_aggs.put(agg.name, agg);
        try self.inst_agg_order.append(agg);
        try self.agg_forward.append(c_name);

        var order = std.ArrayList(*FnInfo).init(self.alloc);
        const names = try self.sortedMethodNames(&ai.methods, decl);
        for (names) |mname| {
            const mdecl = ai.methods.get(mname) orelse continue;
            const info = try self.alloc.create(FnInfo);
            const key = try self.fmt("{s}.{s}", .{ inst.mangled, mname });
            var params = std.ArrayList(ParamC).init(self.alloc);
            var ret: Ty = Ty.void;
            if (p_sig: {
                if (self.program) |prog| break :p_sig prog.fn_sigs.get(key);
                break :p_sig null;
            }) |sig| {
                for (sig.params, 0..) |pi, idx| {
                    const is_self = idx == 0 and idx < mdecl.params.len and mdecl.params[idx].is_self;
                    const pname = if (idx < mdecl.params.len) mdecl.params[idx].name else try self.fmt("a{d}", .{idx});
                    const cname = if (is_self) "self" else try self.cIdent(pname);
                    try params.append(.{
                        .name = pname,
                        .cname = cname,
                        .ty = try self.tyFromTypeId(pi.ty),
                        .is_self = is_self,
                    });
                }
                ret = try self.tyFromTypeId(sig.ret);
            } else {
                for (mdecl.params) |prm| {
                    try params.append(.{
                        .name = prm.name,
                        .cname = if (prm.is_self) "self" else try self.cIdent(prm.name),
                        .ty = try self.tyFromRef(prm.ty),
                        .is_self = prm.is_self,
                    });
                }
                ret = if (mdecl.ret) |r| try self.tyFromRef(r) else Ty.void;
            }
            info.* = .{
                .decl = mdecl,
                .module = module_name,
                .module_path = module_path,
                .ret = ret,
                .params = params.items,
                .is_extern = false,
                .is_test = false,
                .is_method = true,
                .self_agg = agg.name,
                .c_name = try self.uniqueCName(try self.fmt("z_g_{s}_{s}", .{ try self.sanitize(inst.mangled), try self.sanitize(mname) })),
            };
            try agg.methods.put(try self.alloc.dupe(u8, mname), info);
            // Also reachable via Program.call_mangled(call_expr) == "Box$i32.get".
            try self.inst_fns.put(try self.alloc.dupe(u8, key), info);
            try order.append(info);
        }
        agg.method_order = order.items;
    }

    fn makeInstEnum(self: *Self, inst: *const types.Instantiation, ei: *types.EnumInfo) !void {
        const en = try self.alloc.create(EnumInfoC);
        var variants = std.ArrayList(VariantC).init(self.alloc);
        for (ei.variants, 0..) |v, i| {
            try variants.append(.{
                .name = v.name,
                .payload = if (v.payload) |pid| try self.tyFromTypeId(pid) else null,
                .tag = @intCast(i),
            });
        }
        const c_name = try self.uniqueCName(try self.fmt("z_g_{s}", .{try self.sanitize(inst.mangled)}));
        en.* = .{
            .decl = null,
            .name = try self.alloc.dupe(u8, inst.mangled),
            .module = self.opts.modules[0].name,
            .c_name = c_name,
            .tag_c = try self.fmt("{s}_tag", .{c_name}),
            .variants = variants.items,
        };
        try self.inst_enums.put(en.name, en);
        try self.inst_enum_order.append(en);
    }

    fn ensureInstAgg(self: *Self, mangled: []const u8) ![]const u8 {
        const agg = self.inst_aggs.get(mangled) orelse
            return self.cgErr("E0901", .{}, "codegen: generic aggregate instance '{s}' is not registered (checker should have instantiated it)", .{mangled});
        if (self.inst_agg_done.contains(mangled)) return agg.c_name;
        if (self.unit_in_progress.contains(agg.c_name)) return agg.c_name; // forward typedef handles cycles
        try self.unit_in_progress.put(try self.alloc.dupe(u8, agg.c_name), {});
        var code = Buf.init(self.alloc);
        try code.writer().print("struct {s} {{\n", .{agg.c_name});
        if (agg.fields.len == 0) try code.writer().print("  char _z_pad;\n", .{});
        for (agg.fields) |fld| {
            const fc = try self.cType(fld.ty);
            try code.writer().print("  {s} {s};\n", .{ fc, try self.cIdent(fld.name) });
        }
        try code.writer().print("}};", .{});
        try self.addUnit(agg.c_name, code.items);
        _ = self.unit_in_progress.remove(agg.c_name);
        try self.inst_agg_done.put(try self.alloc.dupe(u8, mangled), {});
        return agg.c_name;
    }

    fn ensureInstEnum(self: *Self, mangled: []const u8) ![]const u8 {
        const en = self.inst_enums.get(mangled) orelse
            return self.cgErr("E0901", .{}, "codegen: generic enum instance '{s}' is not registered (checker should have instantiated it)", .{mangled});
        if (self.inst_enum_done.contains(mangled)) return en.c_name;
        if (self.unit_in_progress.contains(en.c_name)) return en.c_name;
        try self.unit_in_progress.put(try self.alloc.dupe(u8, en.c_name), {});
        var code = Buf.init(self.alloc);
        try code.writer().print("typedef enum {{\n", .{});
        for (en.variants, 0..) |v, i| {
            try code.writer().print("  {s}_{s} = {d},\n", .{ en.c_name, try self.sanitize(v.name), i });
        }
        try code.writer().print("}} {s};\n", .{en.tag_c});
        try code.writer().print("typedef struct {{\n  {s} tag;\n", .{en.tag_c});
        var have_payload = false;
        for (en.variants) |v| if (v.payload != null) {
            have_payload = true;
        };
        if (have_payload) {
            try code.writer().print("  union {{\n", .{});
            for (en.variants) |v| {
                if (v.payload) |pty| {
                    const pc = try self.cType(pty);
                    try code.writer().print("    {s} {s};\n", .{ pc, try self.cIdent(v.name) });
                }
            }
            try code.writer().print("  }} u;\n", .{});
        }
        try code.writer().print("}} {s};", .{en.c_name});
        try self.addUnit(en.c_name, code.items);
        _ = self.unit_in_progress.remove(en.c_name);
        try self.inst_enum_done.put(try self.alloc.dupe(u8, mangled), {});
        return en.c_name;
    }

    // -- RFC-0004: generic monomorphization ---------------------------------

    /// Record every C symbol name that is already assigned, so monomorphized
    /// clones can never alias a user function/method/aggregate/enum/const.
    fn registerUsedNames(self: *Self) !void {
        var fit = self.fn_by_mod.iterator();
        while (fit.next()) |entry| {
            const f = entry.value_ptr.*;
            if (f.c_name.len != 0) try self.used_c_names.put(f.c_name, {});
        }
        for (self.agg_order.items) |agg| {
            try self.used_c_names.put(agg.c_name, {});
            var mit = agg.methods.iterator();
            while (mit.next()) |entry| {
                const f = entry.value_ptr.*;
                if (f.c_name.len != 0) try self.used_c_names.put(f.c_name, {});
            }
        }
        for (self.enum_order.items) |en| {
            try self.used_c_names.put(en.c_name, {});
            try self.used_c_names.put(en.tag_c, {});
        }
        var cit = self.consts.iterator();
        while (cit.next()) |entry| {
            try self.used_c_names.put(entry.value_ptr.*.c_name, {});
        }
    }

    /// Claim `base` if free, else deterministically suffix `_2`, `_3`, ...
    fn uniqueCName(self: *Self, base: []const u8) ![]const u8 {
        if (!self.used_c_names.contains(base)) {
            try self.used_c_names.put(try self.alloc.dupe(u8, base), {});
            return self.alloc.dupe(u8, base);
        }
        var n: u32 = 2;
        while (true) : (n += 1) {
            const cand = try self.fmt("{s}_{d}", .{ base, n });
            if (!self.used_c_names.contains(cand)) {
                try self.used_c_names.put(cand, {});
                return cand;
            }
        }
    }

    /// Look up any top-level function by source name (used to inherit the
    /// module/#line context for a monomorphized clone).
    fn findAnyFnByName(self: *Self, name: []const u8) ?*FnInfo {
        if (self.fn_by_name.get(name)) |list| {
            for (list.items) |f| {
                if (!f.is_method) return f;
            }
        }
        return null;
    }

    /// Build the codegen view of one `Program.instantiations` entry. The
    /// checker stores a *cloned* `FnDecl` whose parameter/return TypeRefs are
    /// already substituted to concrete types, so the normal FnInfo/genFnBody
    /// path applies unchanged.
    fn makeInstFn(self: *Self, inst: *const types.Instantiation) !*FnInfo {
        const fd = inst.fn_decl orelse
            return self.cgErr("E0901", .{}, "codegen: instantiation '{s}' has no fn_decl", .{inst.mangled});
        const base = self.findAnyFnByName(inst.base_name);
        const mod = if (base) |b| ModuleInput{
            .name = b.module,
            .path = b.module_path,
            .file = self.opts.modules[0].file,
        } else self.opts.modules[0];
        const info = try self.makeFn(mod, fd, false, null);
        // RFC-0004 mangling: `id$i32` sanitizes to `id_i32`, which could alias a
        // user function `fn id_i32`. Dedicated `z_g_` prefix + uniqueness check
        // keeps instantiation symbols out of the user symbol namespace.
        info.c_name = try self.uniqueCName(try self.fmt("z_g_{s}", .{try self.sanitize(inst.mangled)}));
        try self.inst_fns.put(try self.alloc.dupe(u8, inst.mangled), info);
        return info;
    }

    /// Resolve a mangled call target, creating its FnInfo on first use.
    fn ensureInstFn(self: *Self, mangled: []const u8) ?*FnInfo {
        if (self.inst_fns.get(mangled)) |f| return f;
        const p = self.program orelse return null;
        for (p.instantiations.items) |*inst| {
            if (inst.kind != .func) continue;
            if (!std.mem.eql(u8, inst.mangled, mangled)) continue;
            return self.makeInstFn(inst) catch null;
        }
        return null;
    }

    // -- generation: declarations, prototypes, globals ----------------------

    fn emitInstUnits(self: *Self) !void {
        for (self.inst_enum_order.items) |en| _ = try self.ensureInstEnum(en.name);
        for (self.inst_agg_order.items) |agg| _ = try self.ensureInstAgg(agg.name);
    }

    fn genAll(self: *Self) !void {
        // Enums/aggregates first so #line directives and type units are ordered.
        // RFC-0005: generic base declarations never emit C; instances do.
        for (self.opts.modules) |m| {
            for (m.file.items) |item| switch (item) {
                .struct_decl => |sd| {
                    if (sd.generics.len != 0) continue;
                    _ = try self.ensureNamed(sd.name);
                },
                .enum_decl => |ed| {
                    if (ed.generics.len != 0) continue;
                    _ = try self.ensureNamed(ed.name);
                },
                else => {},
            };
        }
        try self.emitInstUnits();
        for (self.opts.modules) |m| {
            self.cur_module = m.name;
            self.cur_module_path = m.path;
            for (m.file.items) |item| switch (item) {
                .fn_decl => |fd| {
                    // RFC-0004 §代码生成: generic declarations never emit C;
                    // their monomorphized clones are emitted below.
                    if (fd.generics.len != 0) continue;
                    const info = self.resolveModuleFn(m.name, fd.name) orelse continue;
                    try self.genProto(info);
                },
                .struct_decl => |sd| {
                    if (sd.generics.len != 0) continue; // emitted via instances
                    const agg = self.aggs.get(try self.lastPathComponent(sd.name)) orelse continue;
                    var it = agg.methods.iterator();
                    while (it.next()) |entry| {
                        if (entry.value_ptr.*.decl.generics.len != 0) continue;
                        try self.genProto(entry.value_ptr.*);
                    }
                },
                .impl_decl => |impl| {
                    const agg = self.aggs.get(try self.lastPathComponent(impl.target)) orelse continue;
                    for (impl.methods) |md| {
                        if (md.generics.len != 0) continue;
                        if (agg.methods.get(md.name)) |info| try self.genProto(info);
                    }
                },
                .const_decl => |cd| try self.genGlobalConst(m, cd),
                .enum_decl, .interface_decl, .error_set_decl => {},
            };
        }
        // RFC-0004: one C prototype+definition per deduped function instantiation.
        var inst_ready = std.ArrayList(*FnInfo).init(self.alloc);
        if (self.program) |p| {
            for (p.instantiations.items) |*inst| {
                if (inst.kind != .func) continue; // generic aggregates: E0500 (M2-3)
                const info = try self.makeInstFn(inst);
                if (self.inst_emitted.contains(inst.mangled)) continue;
                try self.inst_emitted.put(try self.alloc.dupe(u8, inst.mangled), {});
                try self.genProto(info);
                try inst_ready.append(info);
            }
        }
        for (self.inst_agg_order.items) |agg| {
            for (agg.method_order) |info| try self.genProto(info);
        }
        // Bodies, in declaration order.
        for (self.opts.modules) |m| {
            self.cur_module = m.name;
            self.cur_module_path = m.path;
            for (m.file.items) |item| switch (item) {
                .fn_decl => |fd| {
                    if (fd.generics.len != 0) continue; // emitted via instantiations only
                    const info = self.resolveModuleFn(m.name, fd.name) orelse continue;
                    if (fd.body != null and !info.is_extern) try self.genFnBody(info);
                },
                .struct_decl => |sd| {
                    if (sd.generics.len != 0) continue; // emitted via instances
                    const agg = self.aggs.get(try self.lastPathComponent(sd.name)) orelse continue;
                    for (sd.methods) |md| {
                        if (md.generics.len != 0) continue;
                        if (agg.methods.get(md.name)) |info| {
                            if (md.body != null) try self.genFnBody(info);
                        }
                    }
                },
                .impl_decl => |impl| {
                    const agg = self.aggs.get(try self.lastPathComponent(impl.target)) orelse continue;
                    for (impl.methods) |md| {
                        if (md.generics.len != 0) continue;
                        if (agg.methods.get(md.name)) |info| {
                            if (md.body != null) try self.genFnBody(info);
                        }
                    }
                },
                .const_decl, .enum_decl, .interface_decl, .error_set_decl => {},
            };
        }
        for (inst_ready.items) |info| {
            try self.genFnBody(info);
        }
        for (self.inst_agg_order.items) |agg| {
            for (agg.method_order) |info| {
                if (info.decl.body != null) try self.genFnBody(info);
            }
        }
    }

    fn genProto(self: *Self, f: *FnInfo) !void {
        if (f.c_name.len == 0) return;
        const ret = try self.cType(f.ret);
        const params = try self.cParamList(f);
        const text = if (f.is_extern)
            try self.fmt("extern {s} {s}({s});", .{ ret, f.c_name, params })
        else
            try self.fmt("{s} {s}({s});", .{ ret, f.c_name, params });
        try self.protos.append(text);
    }

    fn cParamList(self: *Self, f: *FnInfo) ![]const u8 {
        if (f.params.len == 0) return "void";
        var out = Buf.init(self.alloc);
        for (f.params, 0..) |p, i| {
            if (i != 0) try out.appendSlice(", ");
            const pc = try self.cType(p.ty);
            try out.writer().print("{s} {s}", .{ pc, p.cname });
        }
        return out.items;
    }

    fn genGlobalConst(self: *Self, m: ModuleInput, cd: *const ast.ConstDecl) !void {
        self.cur_module = m.name;
        self.cur_module_path = m.path;
        const info = self.resolveConst(m.name, cd.name) orelse return;
        var buf = Buf.init(self.alloc);
        const expect: ?Ty = info.ty;
        const val = try self.expr(&buf, cd.value, expect);
        if (buf.items.len != 0) {
            return self.cgErr("E0901", cd.span, "codegen: `const` initializer must be a compile-time expression", .{});
        }
        const ty = info.ty orelse val.ty;
        const tc = try self.cType(ty);
        const line_text = try self.fmt("static const {s} {s} = {s};", .{ tc, info.c_name, val.text });
        try self.globals.append(line_text);
    }

    // -- output assembly ----------------------------------------------------

    fn assemble(self: *Self) !void {
        const w = self.output.writer();
        try self.output.appendSlice("/* Generated by the Z compiler (z 0.1.0, M1 C99 backend).\n");
        try self.output.appendSlice(" * Self-contained translation unit; do not edit.\n");
        for (self.opts.modules) |m| {
            try w.print(" *   module {s}: {s}\n", .{ m.name, m.path });
        }
        try self.output.appendSlice(" * Error model: struct { uint32_t err; T val; } by value, 0 == ok (§13.1).\n");
        try self.output.appendSlice(" */\n\n");
        try self.output.appendSlice("#include \"zrt.h\"\n");
        try self.output.appendSlice("#include <stdint.h>\n#include <stddef.h>\n#include <stdbool.h>\n#include <stdlib.h>\n#include <stdio.h>\n\n");
        // Forward typedefs for every aggregate (enables mutual pointer fields).
        for (self.agg_forward.items) |name| {
            try w.print("typedef struct {s} {s};\n", .{ name, name });
        }
        try self.output.appendSlice("\n/* ---- type definitions ---- */\n");
        for (self.units.items) |u| {
            try self.output.appendSlice(u);
            try self.output.append('\n');
        }
        // Error-code constants (sorted by code: deterministic output).
        if (self.error_list.items.len != 0) {
            try self.output.appendSlice("\n/* ---- error codes (Program.error_names) ---- */\n");
            var i: usize = 0;
            // error_list was sorted by code at build time; later interned names
            // are appended in first-seen order, so sort a copy for the output.
            var sorted = std.ArrayList(ErrEntry).init(self.alloc);
            try sorted.appendSlice(self.error_list.items);
            std.mem.sort(ErrEntry, sorted.items, {}, struct {
                fn lt(_: void, a: ErrEntry, b: ErrEntry) bool {
                    return a.code < b.code;
                }
            }.lt);
            while (i < sorted.items.len) : (i += 1) {
                const e = sorted.items[i];
                try w.print("#define Z_ERR_{s} {d}u\n", .{ try self.sanitize(e.name), e.code });
            }
        }
        try self.output.appendSlice("\n/* ---- globals ---- */\n");
        for (self.globals.items) |g| {
            try self.output.appendSlice(g);
            try self.output.append('\n');
        }
        try self.output.appendSlice("\n/* ---- prototypes ---- */\n");
        for (self.protos.items) |p| {
            try self.output.appendSlice(p);
            try self.output.append('\n');
        }
        try self.output.appendSlice("\n/* ---- function bodies ---- */\n");
        for (self.bodies.items) |b| {
            try self.output.appendSlice(b);
            try self.output.append('\n');
        }
        try self.genEntryPoint();
    }

    fn entryModuleInput(self: *Self) ModuleInput {
        return self.opts.modules[0];
    }

    // =========================================================================
    // Expressions
    // =========================================================================

    fn exprTy(self: *Self, e: *const ast.Expr, expect: ?Ty) anyerror!Ty {
        if (self.programTy(e)) |t| return t;
        return self.inferExprTy(e, expect);
    }

    fn declareTemp(self: *Self, buf: *Buf, ty: Ty, prefix: []const u8) ![]const u8 {
        const name = try self.tmp(prefix);
        const tc = try self.cType(ty);
        try self.line(buf, "{s} {s} = {{0}};", .{ tc, name });
        return name;
    }

    /// Apply the implicit `T` -> `?T` promotion (§9.2) where a typed
    /// destination expects an optional. Never wraps unknown/optional values.
    fn coerce(self: *Self, v: Val, target: Ty) !Val {
        switch (target) {
            .optional => |inner| {
                switch (v.ty) {
                    .optional, .null_ty, .unknown => return v,
                    else => {},
                }
                const rc = try self.cType(target);
                const ic = try self.cType(inner.*);
                _ = ic;
                return .{
                    .text = try self.fmt("({s}){{ .has = true, .val = {s} }}", .{ rc, v.text }),
                    .ty = target,
                };
            },
            else => return v,
        }
    }

    fn cStringLiteral(self: *Self, bytes: []const u8) ![]const u8 {
        var out = Buf.init(self.alloc);
        try out.append('"');
        for (bytes) |b| {
            switch (b) {
                '"' => try out.appendSlice("\\\""),
                '\\' => try out.appendSlice("\\\\"),
                '\n' => try out.appendSlice("\\n"),
                '\t' => try out.appendSlice("\\t"),
                '\r' => try out.appendSlice("\\r"),
                '?' => try out.appendSlice("\\?"),
                else => {
                    if (b >= 0x20 and b < 0x7f) {
                        try out.append(b);
                    } else {
                        const v: u32 = b;
                        try out.append('\\');
                        try out.append(@intCast('0' + ((v >> 6) & 7)));
                        try out.append(@intCast('0' + ((v >> 3) & 7)));
                        try out.append(@intCast('0' + (v & 7)));
                    }
                },
            }
        }
        try out.append('"');
        return out.items;
    }

    fn strVal(self: *Self, bytes: []const u8) !Val {
        const lit = try self.cStringLiteral(bytes);
        return .{
            .text = try self.fmt("(zstr){{ (const uint8_t*){s}, {d} }}", .{ lit, bytes.len }),
            .ty = Ty.str,
        };
    }

    fn expr(self: *Self, buf: *Buf, e: *const ast.Expr, expect: ?Ty) anyerror!Val {
        switch (e.*) {
            .int_lit => |x| return self.intLit(x.text, x.span, expect),
            .float_lit => |x| {
                const cleaned = try self.stripUnderscores(x.text);
                const fty: Ty = if (expect) |t| (if (isFloatLike(t)) t else Ty{ .float = 64 }) else Ty{ .float = 64 };
                return .{ .text = cleaned, .ty = fty };
            },
            .string_lit => |x| return self.strVal(x.text),
            .char_lit => |x| return .{ .text = try self.fmt("((char){d})", .{x.value}), .ty = Ty.char_ },
            .bool_lit => |x| return .{ .text = if (x.value) "true" else "false", .ty = Ty.bool_ },
            .null_lit => |x| {
                if (expect) |t| {
                    if (optInner(t) != null) {
                        const tc = try self.cType(t);
                        return .{ .text = try self.fmt("({s}){{0}}", .{tc}), .ty = t };
                    }
                    if (isPtrLike(t)) return .{ .text = "NULL", .ty = t };
                }
                return self.cgErr("E0901", x.span, "codegen: `null` without a known optional type (checker should have resolved it)", .{});
            },
            .ident => |x| {
                if (self.lookupLocal(x.name)) |loc| return .{ .text = loc.cname, .ty = loc.ty, .lvalue = loc.mutable };
                if (std.mem.startsWith(u8, x.name, "error.")) {
                    const ename = x.name["error.".len..];
                    const code = try self.errorCodeOf(ename);
                    return .{ .text = try self.fmt("{d}u", .{code}), .ty = Ty.error_code };
                }
                if (self.resolveConst(self.cur_module, x.name)) |c| {
                    const ty = c.ty orelse try self.inferExprTy(c.decl.value, null);
                    return .{ .text = c.c_name, .ty = ty };
                }
                return self.cgErr("E0901", x.span, "codegen: unresolved identifier '{s}'", .{x.name});
            },
            .self_ref => |x| {
                if (self.lookupLocal("self")) |loc| return .{ .text = loc.cname, .ty = loc.ty, .lvalue = true };
                return self.cgErr("E0901", x.span, "codegen: `self` outside a method", .{});
            },
            .field => |x| return self.fieldExpr(buf, e, x.obj, x.name),
            .index => |x| return self.indexExpr(buf, e, x.obj, x.index),
            .slice_expr => |x| return self.sliceExpr(buf, e, x.obj, x.start, x.end),
            .call => |x| return self.callExpr(buf, e, x.callee, x.args),
            .unary => |x| return self.unaryExpr(buf, x.op, x.operand, expect),
            .binary => |x| return self.binaryExpr(buf, x.op, x.lhs, x.rhs),
            .struct_init => |x| return self.structInit(buf, e, expect, x.type_name, x.fields),
            .array_lit => |x| return self.arrayLit(buf, e, x.ty, x.elems),
            .enum_lit => |x| return self.enumLit(buf, e, x.name, x.payload, expect),
            .cast => |x| {
                const ty = try self.tyFromRef(x.ty);
                const v = try self.expr(buf, x.operand, ty);
                const tc = try self.cType(ty);
                return .{ .text = try self.fmt("(({s})({s}))", .{ tc, v.text }), .ty = ty };
            },
            .try_expr => |x| return self.tryExpr(buf, e, x.operand),
            .try_block => |x| return self.tryBlock(buf, x.block),
            .catch_expr => |x| return self.catchExpr(buf, e, x.operand, x.binding, x.handler, expect),
            .orelse_expr => |x| return self.orelseExpr(buf, e, x.operand, x.fallback, expect),
            .unwrap => |x| return self.unwrapExpr(buf, e, x.operand),
            .builtin => |x| return self.maybeAutoTry(buf, try self.builtinExpr(buf, x.name, x.args, x.span, expect)),
            .if_expr => |x| return self.ifExpr(buf, x, expect),
            .match_expr => |x| return self.matchExpr(buf, x, expect),
            .block => |x| return self.blockValue(buf, x, expect, false),
            .unsafe_block => |x| return self.blockValue(buf, x.block, expect, false),
        }
    }

    fn stripUnderscores(self: *Self, text: []const u8) ![]const u8 {
        var out = Buf.init(self.alloc);
        for (text) |ch| {
            if (ch != '_') try out.append(ch);
        }
        return out.items;
    }

    fn intLit(self: *Self, raw_text: []const u8, span: diag.Span, expect: ?Ty) !Val {
        const cleaned = try self.stripUnderscores(raw_text);
        const value = std.fmt.parseInt(u64, cleaned, 0) catch {
            return self.cgErr("E0901", span, "codegen: invalid integer literal '{s}'", .{raw_text});
        };
        const ty: Ty = if (expect) |t| (if (isIntLike(t)) t else if (isFloatLike(t)) t else i32Ty()) else i32Ty();
        if (isFloatLike(ty)) {
            return .{ .text = try self.fmt("{s}.0", .{cleaned}), .ty = ty };
        }
        if (value > @as(u64, @intCast(std.math.maxInt(i64)))) {
            return .{ .text = try self.fmt("{d}ull", .{value}), .ty = Ty{ .int = .{ .bits = 64, .signed = false } } };
        }
        return .{ .text = try self.fmt("{d}", .{value}), .ty = ty };
    }

    fn fieldExpr(self: *Self, buf: *Buf, e: *const ast.Expr, obj: *const ast.Expr, name: []const u8) !Val {
        _ = e;
        if (obj.* == .ident) {
            const obj_ident = obj.ident;
            if (self.lookupLocal(obj_ident.name) == null) {
                if (self.resolveAlias(self.cur_module, obj_ident.name)) |target| {
                    if (self.resolveConst(target, name)) |c| {
                        const ty = c.ty orelse try self.inferExprTy(c.decl.value, null);
                        return .{ .text = c.c_name, .ty = ty };
                    }
                }
                if (self.resolveConst(self.cur_module, obj_ident.name)) |c| {
                    const cty = c.ty orelse Ty.unknown;
                    if (self.aggForTy(cty)) |agg| {
                        if (self.fieldOf(agg, name)) |f| {
                            return .{ .text = try self.fmt("{s}.{s}", .{ c.c_name, try self.cIdent(name) }), .ty = f.ty };
                        }
                    }
                }
            }
        }
        const objv = try self.expr(buf, obj, null);
        const obj_ty = objv.ty;
        switch (obj_ty) {
            .str, .slice => {
                if (std.mem.eql(u8, name, "len")) {
                    return .{ .text = try self.fmt("(({s}).len)", .{objv.text}), .ty = usizeTy() };
                }
                if (std.mem.eql(u8, name, "ptr")) {
                    const pty: Ty = switch (obj_ty) {
                        .str => Ty{ .many_ptr = try self.mk(Ty{ .int = .{ .bits = 8, .signed = false } }) },
                        .slice => |p| Ty{ .many_ptr = p },
                        else => Ty.unknown,
                    };
                    return .{ .text = try self.fmt("(({s}).ptr)", .{objv.text}), .ty = pty };
                }
            },
            else => {},
        }
        const agg = self.aggForTy(obj_ty) orelse {
            const child: ?Ty = switch (obj_ty) {
                .ptr => |p| p.child.*,
                .raw_ptr => |p| p.child.*,
                else => null,
            };
            if (child) |ct| {
                if (self.aggForTy(ct)) |agg2| {
                    if (self.fieldOf(agg2, name)) |f| {
                        return .{ .text = try self.fmt("(({s})->{s})", .{ objv.text, try self.cIdent(name) }), .ty = f.ty };
                    }
                }
            }
            return .{ .text = try self.fmt("(({s}).{s})", .{ objv.text, try self.cIdent(name) }), .ty = Ty.unknown };
        };
        const fld = self.fieldOf(agg, name) orelse
            return self.cgErr("E0901", .{}, "codegen: unknown field '{s}' on '{s}'", .{ name, agg.name });
        const sep: []const u8 = switch (obj_ty) {
            .ptr, .raw_ptr => "->",
            else => ".",
        };
        const obj_lvalue = objv.lvalue or switch (obj_ty) {
            .ptr, .raw_ptr => true,
            else => false,
        };
        return .{
            .text = try self.fmt("(({s}){s}{s})", .{ objv.text, sep, try self.cIdent(name) }),
            .ty = fld.ty,
            .lvalue = obj_lvalue,
        };
    }

    fn indexExpr(self: *Self, buf: *Buf, e: *const ast.Expr, obj: *const ast.Expr, idx: *const ast.Expr) !Val {
        _ = e;
        const objv = try self.expr(buf, obj, null);
        const idv = try self.expr(buf, idx, usizeTy());
        switch (objv.ty) {
            .str => {
                const tmpv = try self.tmp("z_s");
                try self.line(buf, "zstr {s} = {s};", .{ tmpv, objv.text });
                return .{
                    .text = try self.fmt("({s}).ptr[zrt_check_index((size_t)({s}), ({s}).len)]", .{ tmpv, idv.text, tmpv }),
                    .ty = Ty{ .int = .{ .bits = 8, .signed = false } },
                    .lvalue = true,
                };
            },
            .slice => |elem| {
                const stc = try self.cType(objv.ty);
                const tmpv = try self.tmp("z_sl");
                try self.line(buf, "{s} {s} = {s};", .{ stc, tmpv, objv.text });
                return .{
                    .text = try self.fmt("({s}).ptr[zrt_check_index((size_t)({s}), ({s}).len)]", .{ tmpv, idv.text, tmpv }),
                    .ty = elem.*,
                    .lvalue = true,
                };
            },
            .array => |a| {
                const atc = try self.cType(objv.ty);
                if (objv.lvalue) {
                    const tp = try self.tmp("z_ap");
                    try self.line(buf, "{s}* {s} = &({s});", .{ atc, tp, objv.text });
                    return .{
                        .text = try self.fmt("({s})->d[zrt_check_index((size_t)({s}), {d})]", .{ tp, idv.text, a.len }),
                        .ty = a.elem.*,
                        .lvalue = true,
                    };
                }
                const tmpv = try self.tmp("z_ar");
                try self.line(buf, "{s} {s} = {s};", .{ atc, tmpv, objv.text });
                return .{
                    .text = try self.fmt("({s}).d[zrt_check_index((size_t)({s}), {d})]", .{ tmpv, idv.text, a.len }),
                    .ty = a.elem.*,
                    .lvalue = true,
                };
            },
            .many_ptr, .raw_ptr => {
                const elem: Ty = switch (objv.ty) {
                    .many_ptr => |p| p.*,
                    .raw_ptr => |p| p.child.*,
                    else => Ty.unknown,
                };
                return .{ .text = try self.fmt("(({s})[(size_t)({s})])", .{ objv.text, idv.text }), .ty = elem, .lvalue = true };
            },
            else => return self.cgErr("E0901", .{}, "codegen: cannot index this type in M1", .{}),
        }
    }

    fn sliceExpr(self: *Self, buf: *Buf, e: *const ast.Expr, obj: *const ast.Expr, start: ?*const ast.Expr, end: ?*const ast.Expr) !Val {
        _ = e;
        const objv = try self.expr(buf, obj, null);
        switch (objv.ty) {
            .str => {
                const tmpv = try self.tmp("z_ss");
                try self.line(buf, "zstr {s} = {s};", .{ tmpv, objv.text });
                const sv = if (start) |s| (try self.expr(buf, s, usizeTy())).text else "((size_t)0)";
                const ev = if (end) |en| (try self.expr(buf, en, usizeTy())).text else try self.fmt("({s}).len", .{tmpv});
                return .{
                    .text = try self.fmt("zrt_str_sub({s}, (size_t)({s}), (size_t)({s}))", .{ tmpv, sv, ev }),
                    .ty = Ty.str,
                };
            },
            .slice => |elem| {
                const stc = try self.cType(objv.ty);
                const tmpv = try self.tmp("z_sl2");
                try self.line(buf, "{s} {s} = {s};", .{ stc, tmpv, objv.text });
                const st = try self.tmp("z_st");
                const en2 = try self.tmp("z_en");
                const sv = if (start) |s| (try self.expr(buf, s, usizeTy())).text else "((size_t)0)";
                const ev = if (end) |en| (try self.expr(buf, en, usizeTy())).text else try self.fmt("({s}).len", .{tmpv});
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ st, sv });
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ en2, ev });
                try self.line(buf, "zrt_check_slice({s}, {s}, ({s}).len);", .{ st, en2, tmpv });
                const new_ty = Ty{ .slice = try self.mk(elem.*) };
                const newc = try self.cType(new_ty);
                return .{
                    .text = try self.fmt("({s}){{ ({s}).ptr + {s}, {s} - {s} }}", .{ newc, tmpv, st, en2, st }),
                    .ty = new_ty,
                };
            },
            .array => |a| {
                const atc = try self.cType(objv.ty);
                var base: []const u8 = undefined;
                if (objv.lvalue) {
                    const tp = try self.tmp("z_ap2");
                    try self.line(buf, "{s}* {s} = &({s});", .{ atc, tp, objv.text });
                    base = try self.fmt("({s})->d", .{tp});
                } else {
                    const tv = try self.tmp("z_ar2");
                    try self.line(buf, "{s} {s} = {s};", .{ atc, tv, objv.text });
                    base = try self.fmt("({s}).d", .{tv});
                }
                const st = try self.tmp("z_st");
                const en2 = try self.tmp("z_en");
                const sv = if (start) |sb| (try self.expr(buf, sb, usizeTy())).text else "((size_t)0)";
                const ev = if (end) |en| (try self.expr(buf, en, usizeTy())).text else try self.fmt("((size_t){d})", .{a.len});
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ st, sv });
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ en2, ev });
                try self.line(buf, "zrt_check_slice({s}, {s}, (size_t){d});", .{ st, en2, a.len });
                const new_ty = Ty{ .slice = try self.mk(a.elem.*) };
                const newc = try self.cType(new_ty);
                return .{
                    .text = try self.fmt("({s}){{ {s} + {s}, {s} - {s} }}", .{ newc, base, st, en2, st }),
                    .ty = new_ty,
                };
            },
            else => return self.cgErr("E0901", .{}, "codegen: slicing is only supported for `str`, slices and fixed arrays in M1", .{}),
        }
    }

    fn unaryExpr(self: *Self, buf: *Buf, op: ast.UnaryOp, operand: *const ast.Expr, expect: ?Ty) !Val {
        var operand_expect: ?Ty = null;
        if (expect) |t| {
            if (isIntLike(t) or isFloatLike(t)) operand_expect = t;
        }
        const v = try self.expr(buf, operand, operand_expect);
        switch (op) {
            .neg => {
                const rty: Ty = if (expect) |t| (if (isIntLike(t) or isFloatLike(t)) t else v.ty) else v.ty;
                if (isIntLike(rty)) {
                    const sfx = try self.intSuffix(rty);
                    return .{ .text = try self.fmt("zrt_neg_{s}({s})", .{ sfx, v.text }), .ty = rty };
                }
                return .{ .text = try self.fmt("(-({s}))", .{v.text}), .ty = rty };
            },
            .not => return .{ .text = try self.fmt("(!({s}))", .{v.text}), .ty = Ty.bool_ },
            .bit_not => return .{ .text = try self.fmt("(~({s}))", .{v.text}), .ty = v.ty },
            .deref => {
                const inner: Ty = switch (v.ty) {
                    .ptr => |p| p.child.*,
                    .raw_ptr => |p| p.child.*,
                    .many_ptr => |p| p.*,
                    else => Ty.unknown,
                };
                return .{ .text = try self.fmt("(*({s}))", .{v.text}), .ty = inner };
            },
            .addr_of, .addr_of_mut => {
                const mutable = op == .addr_of_mut;
                const pty = Ty{ .ptr = .{ .child = try self.mk(v.ty), .mutable = mutable } };
                return .{ .text = try self.fmt("(&({s}))", .{v.text}), .ty = pty };
            },
        }
    }

    fn intSuffix(self: *Self, ty: Ty) ![]const u8 {
        return switch (ty) {
            .int => |i| try self.fmt("{s}{d}", .{ if (i.signed) "i" else "u", i.bits }),
            .char_ => "i8",
            .bool_ => "u8",
            else => "i64",
        };
    }

    fn binaryExpr(self: *Self, buf: *Buf, op: ast.BinaryOp, lhs: *const ast.Expr, rhs: *const ast.Expr) !Val {
        if (op == .and_ or op == .or_) {
            const lv = try self.expr(buf, lhs, Ty.bool_);
            var fresh = Buf.init(self.alloc);
            const rv = try self.expr(&fresh, rhs, Ty.bool_);
            if (fresh.items.len == 0) {
                const o: []const u8 = if (op == .and_) "&&" else "||";
                return .{ .text = try self.fmt("(({s}) {s} ({s}))", .{ lv.text, o, rv.text }), .ty = Ty.bool_ };
            }
            const t = try self.tmp("z_sc");
            try self.line(buf, "bool {s} = ({s});", .{ t, lv.text });
            if (op == .and_) {
                try self.line(buf, "if ({s}) {{", .{t});
            } else {
                try self.line(buf, "if (!({s})) {{", .{t});
            }
            self.indent += 1;
            try self.raw(buf, fresh.items);
            try self.line(buf, "{s} = ({s});", .{ t, rv.text });
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = t, .ty = Ty.bool_ };
        }
        const lv = try self.expr(buf, lhs, null);
        const rv = try self.expr(buf, rhs, if (isUnknown(lv.ty)) null else lv.ty);
        if (isStrLikeFree(lv.ty) or isStrLikeFree(rv.ty)) {
            return switch (op) {
                .eq => .{ .text = try self.fmt("zrt_str_eq({s}, {s})", .{ lv.text, rv.text }), .ty = Ty.bool_ },
                .ne => .{ .text = try self.fmt("(!zrt_str_eq({s}, {s}))", .{ lv.text, rv.text }), .ty = Ty.bool_ },
                .lt => .{ .text = try self.fmt("zrt_str_cmp({s}, {s}) < 0", .{ lv.text, rv.text }), .ty = Ty.bool_ },
                .le => .{ .text = try self.fmt("zrt_str_cmp({s}, {s}) <= 0", .{ lv.text, rv.text }), .ty = Ty.bool_ },
                .gt => .{ .text = try self.fmt("zrt_str_cmp({s}, {s}) > 0", .{ lv.text, rv.text }), .ty = Ty.bool_ },
                .ge => .{ .text = try self.fmt("zrt_str_cmp({s}, {s}) >= 0", .{ lv.text, rv.text }), .ty = Ty.bool_ },
                else => self.cgErr("E0901", .{}, "codegen: unsupported operator on `str`", .{}),
            };
        }
        if (self.enumForTy(lv.ty)) |_| {
            if (op == .eq or op == .ne) {
                const o: []const u8 = if (op == .eq) "==" else "!=";
                return .{ .text = try self.fmt("(({s}).tag {s} ({s}).tag)", .{ lv.text, o, rv.text }), .ty = Ty.bool_ };
            }
        }
        const int_ty: Ty = if (!isUnknown(lv.ty)) lv.ty else rv.ty;
        switch (op) {
            .add, .sub, .mul, .div, .mod => {
                if (isIntLike(int_ty)) {
                    const sfx = try self.intSuffix(int_ty);
                    const base: []const u8 = switch (op) {
                        .add => "add",
                        .sub => "sub",
                        .mul => "mul",
                        .div => "div",
                        .mod => "rem",
                        else => unreachable,
                    };
                    return .{
                        .text = try self.fmt("zrt_{s}_{s}({s}, {s})", .{ base, sfx, lv.text, rv.text }),
                        .ty = int_ty,
                    };
                }
                const o: []const u8 = switch (op) {
                    .add => "+",
                    .sub => "-",
                    .mul => "*",
                    .div => "/",
                    .mod => "%",
                    else => unreachable,
                };
                return .{ .text = try self.fmt("(({s}) {s} ({s}))", .{ lv.text, o, rv.text }), .ty = int_ty };
            },
            .eq, .ne, .lt, .le, .gt, .ge => {
                const o: []const u8 = switch (op) {
                    .eq => "==",
                    .ne => "!=",
                    .lt => "<",
                    .le => "<=",
                    .gt => ">",
                    .ge => ">=",
                    else => unreachable,
                };
                return .{ .text = try self.fmt("({s}) {s} ({s})", .{ lv.text, o, rv.text }), .ty = Ty.bool_ };
            },
            .bit_and, .bit_or, .bit_xor => {
                const o: []const u8 = switch (op) {
                    .bit_and => "&",
                    .bit_or => "|",
                    .bit_xor => "^",
                    else => unreachable,
                };
                return .{ .text = try self.fmt("(({s}) {s} ({s}))", .{ lv.text, o, rv.text }), .ty = int_ty };
            },
            .shl, .shr => {
                if (isIntLike(int_ty)) {
                    const sfx = try self.intSuffix(int_ty);
                    const base: []const u8 = if (op == .shl) "shl" else "shr";
                    return .{
                        .text = try self.fmt("zrt_{s}_{s}({s}, (uint32_t)({s}))", .{ base, sfx, lv.text, rv.text }),
                        .ty = int_ty,
                    };
                }
                const o: []const u8 = if (op == .shl) "<<" else ">>";
                return .{ .text = try self.fmt("(({s}) {s} ({s}))", .{ lv.text, o, rv.text }), .ty = int_ty };
            },
            .and_, .or_ => unreachable,
        }
    }

    fn structInit(self: *Self, buf: *Buf, e: *const ast.Expr, expect: ?Ty, type_name: []const u8, fields: []const ast.FieldInit) !Val {
        var agg: ?*AggInfo = null;
        // 1) Checker-resolved expression type (instance names are mangled).
        if (self.programTy(e)) |t| agg = self.aggForTy(t);
        // 2) Expected type from the surrounding annotation/return type.
        if (agg == null) {
            if (expect) |t| agg = self.aggForTy(t);
        }
        // 3) Fall back to the literal's name (non-generic structs only).
        if (agg == null) {
            const last = try self.lastPathComponent(type_name);
            if (self.inst_aggs.get(last)) |a| {
                agg = a;
            } else if (self.aggs.get(last)) |a| {
                if (a.decl.generics.len != 0) {
                    return self.cgErr("E0901", ast.exprSpan(e), "codegen: generic aggregate '{s}' struct literal needs a known instantiation (annotate the binding, e.g. `Box<i32>`)", .{last});
                }
                agg = a;
            }
        }
        const a = agg orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: unknown struct type '{s}'", .{type_name});
        if (self.inst_aggs.contains(a.name)) _ = try self.ensureInstAgg(a.name);
        var out = Buf.init(self.alloc);
        try out.writer().print("({s}){{", .{a.c_name});
        for (fields, 0..) |fld, i| {
            const fld_info = self.fieldOf(a, fld.name) orelse
                return self.cgErr("E0901", fld.span, "codegen: unknown field '{s}' on '{s}'", .{ fld.name, a.name });
            const raw_fld = try self.expr(buf, fld.value, fld_info.ty);
            const fv = try self.coerce(raw_fld, fld_info.ty);
            if (i != 0) try out.appendSlice(", ");
            try out.writer().print(".{s} = {s}", .{ try self.cIdent(fld.name), fv.text });
        }
        try out.appendSlice("}");
        return .{ .text = out.items, .ty = Ty{ .named = a.name } };
    }

    fn arrayLit(self: *Self, buf: *Buf, e: *const ast.Expr, maybe_ty: ?*ast.TypeRef, elems: []const *ast.Expr) !Val {
        _ = e;
        var elem_ty: Ty = Ty.unknown;
        var len: u64 = @intCast(elems.len);
        if (maybe_ty) |tr| {
            switch (tr.*) {
                .array => |a| {
                    elem_ty = try self.tyFromRef(a.elem);
                    len = a.len;
                },
                .inferred_array => |el| elem_ty = try self.tyFromRef(el),
                else => elem_ty = try self.tyFromRef(tr),
            }
            if (len == 0) len = @intCast(elems.len);
        }
        const aty = Ty{ .array = .{ .len = len, .elem = try self.mk(elem_ty) } };
        const atc = try self.cType(aty);
        var out = Buf.init(self.alloc);
        try out.writer().print("({s}){{ .d = {{", .{atc});
        if (elems.len == 0) {
            try out.appendSlice("0");
        } else {
            for (elems, 0..) |el, i| {
                const raw_el = try self.expr(buf, el, elem_ty);
                const ev = try self.coerce(raw_el, elem_ty);
                if (i != 0) try out.appendSlice(", ");
                try out.appendSlice(ev.text);
            }
        }
        try out.appendSlice("} }");
        return .{ .text = out.items, .ty = aty };
    }

    fn enumLit(self: *Self, buf: *Buf, e: *const ast.Expr, name: []const u8, payload: ?*const ast.Expr, expect: ?Ty) !Val {
        var en: ?*EnumInfoC = null;
        if (expect) |ex| en = self.enumForTy(ex);
        if (en == null) en = self.findEnumByVariant(name);
        const en_info = en orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: cannot resolve enum type for '.{s}'", .{name});
        const vidx = en_info.variantIndex(name) orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: enum '{s}' has no variant '{s}'", .{ en_info.name, name });
        const variant = en_info.variants[vidx];
        const tag_name = try self.fmt("{s}_{s}", .{ en_info.c_name, try self.sanitize(variant.name) });
        if (payload) |pv| {
            const pty = variant.payload orelse
                return self.cgErr("E0901", ast.exprSpan(e), "codegen: variant '.{s}' has no payload", .{name});
            const v = try self.expr(buf, pv, pty);
            return .{
                .text = try self.fmt("({s}){{ .tag = {s}, .u = {{ .{s} = {s} }} }}", .{
                    en_info.c_name, tag_name, try self.cIdent(variant.name), v.text,
                }),
                .ty = Ty{ .named = en_info.name },
            };
        }
        return .{
            .text = try self.fmt("({s}){{ .tag = {s} }}", .{ en_info.c_name, tag_name }),
            .ty = Ty{ .named = en_info.name },
        };
    }

    // -- control flow as expressions ---------------------------------------

    fn blockValue(self: *Self, buf: *Buf, b: *const ast.Block, expect: ?Ty, auto_try: bool) !Val {
        const rty = if (expect) |t| t else try self.inferBlockTy(b);
        if (isVoid(rty)) {
            try self.blockScoped(buf, b, expect, auto_try, null);
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const slot = try self.declareTemp(buf, rty, "z_bv");
        try self.blockScoped(buf, b, rty, auto_try, slot);
        return .{ .text = slot, .ty = rty };
    }

    fn blockScoped(self: *Self, buf: *Buf, b: *const ast.Block, expect: ?Ty, auto_try: bool, result_slot: ?[]const u8) !void {
        self.scope_seq += 1;
        try self.pushScope();
        const defer_base = self.defer_stack.items.len;
        try self.line(buf, "{{", .{});
        self.indent += 1;
        if (auto_try) self.auto_try_depth += 1;
        for (b.stmts) |st| try self.stmt(buf, st, auto_try);
        if (b.tail) |tail| {
            const v = try self.expr(buf, tail, expect);
            if (auto_try and isErrorUnion(v.ty)) {
                try self.propagate(buf, v);
            } else if (result_slot) |slot| {
                const cv = if (expect) |et| try self.coerce(v, et) else v;
                try self.line(buf, "{s} = {s};", .{ slot, cv.text });
            } else {
                try self.line(buf, "(void)({s});", .{v.text});
            }
        }
        if (auto_try) self.auto_try_depth -= 1;
        try self.emitDefersTo(buf, defer_base);
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        while (self.defer_stack.items.len > defer_base) {
            _ = self.defer_stack.pop();
        }
        self.popScope();
    }

    fn propagate(self: *Self, buf: *Buf, v: Val) anyerror!void {
        const inner = errInner(v.ty) orelse
            return self.cgErr("E0901", .{}, "codegen: internal: propagate() on a non-error-union value", .{});
        if (isVoid(inner)) {
            const t = try self.tmp("z_pe");
            try self.line(buf, "uint32_t {s} = {s};", .{ t, v.text });
            try self.line(buf, "if ({s} != 0u) {{", .{t});
            self.indent += 1;
            try self.emitReturnErr(buf, t);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        } else {
            const etc = try self.cType(v.ty);
            const t = try self.tmp("z_pe");
            try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
            try self.line(buf, "if ({s}.err != 0u) {{", .{t});
            self.indent += 1;
            try self.emitReturnErr(buf, try self.fmt("{s}.err", .{t}));
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        }
    }

    /// Block-level `try`: wrap a fallible call result so errors propagate to
    /// the enclosing function immediately, yielding the success value.
    /// C zero initializer for a lowered type: `{0}` for aggregates, `0` for
    /// scalars (avoids -Wbraced-scalar-init).
    fn zeroInitText(self: *Self, ty: Ty) []const u8 {
        _ = self;
        return switch (ty) {
            .void, .bool_, .char_, .int, .float, .str, .many_ptr, .ptr, .raw_ptr, .error_code, .null_ty, .unknown => "0",
            .slice, .array, .optional, .error_union, .named => "{0}",
        };
    }

    fn maybeAutoTry(self: *Self, buf: *Buf, v: Val) !Val {
        if (self.auto_try_depth == 0) return v;
        if (!isErrorUnion(v.ty)) return v;
        const inner = errInner(v.ty).?;
        if (isVoid(inner)) {
            const t = try self.tmp("z_at");
            try self.line(buf, "uint32_t {s} = {s};", .{ t, v.text });
            try self.line(buf, "if ({s} != 0u) {{", .{t});
            self.indent += 1;
            try self.emitReturnErr(buf, t);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const etc = try self.cType(v.ty);
        const t = try self.tmp("z_at");
        try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
        try self.line(buf, "if ({s}.err != 0u) {{", .{t});
        self.indent += 1;
        try self.emitReturnErr(buf, try self.fmt("{s}.err", .{t}));
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        return .{ .text = try self.fmt("{s}.val", .{t}), .ty = inner };
    }

    fn emitReturnErr(self: *Self, buf: *Buf, code_text: []const u8) !void {
        try self.emitDefersAll(buf);
        switch (self.fn_ret) {
            .error_union => |inner| {
                if (isVoid(inner.*)) {
                    try self.line(buf, "return {s};", .{code_text});
                } else {
                    const rc = try self.cType(self.fn_ret);
                    const zi = self.zeroInitText(inner.*);
                    try self.line(buf, "return ({s}){{ .err = {s}, .val = {s} }};", .{ rc, code_text, zi });
                }
            },
            else => return self.cgErr("E0901", .{}, "codegen: fallible operation inside a function that does not return `!T`", .{}),
        }
    }

    fn tryExpr(self: *Self, buf: *Buf, e: *const ast.Expr, operand: *const ast.Expr) !Val {
        const v = try self.expr(buf, operand, null);
        const inner = errInner(v.ty) orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: `try` operand is not an error union", .{});
        if (isVoid(inner)) {
            const t = try self.tmp("z_te");
            try self.line(buf, "uint32_t {s} = {s};", .{ t, v.text });
            try self.line(buf, "if ({s} != 0u) {{", .{t});
            self.indent += 1;
            try self.emitReturnErr(buf, t);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const etc = try self.cType(v.ty);
        const t = try self.tmp("z_te");
        try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
        try self.line(buf, "if ({s}.err != 0u) {{", .{t});
        self.indent += 1;
        try self.emitReturnErr(buf, try self.fmt("{s}.err", .{t}));
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        return .{ .text = try self.fmt("{s}.val", .{t}), .ty = inner };
    }

    fn tryBlock(self: *Self, buf: *Buf, block: *const ast.Block) !Val {
        const rty = try self.inferBlockTy(block);
        if (isVoid(rty)) {
            try self.blockScoped(buf, block, null, true, null);
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const slot = try self.declareTemp(buf, rty, "z_tb");
        try self.blockScoped(buf, block, rty, true, slot);
        return .{ .text = slot, .ty = rty };
    }

    fn catchExpr(self: *Self, buf: *Buf, e: *const ast.Expr, operand: *const ast.Expr, binding: ?[]const u8, handler: *const ast.Expr, expect: ?Ty) !Val {
        const v = try self.expr(buf, operand, null);
        const inner = errInner(v.ty) orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: `catch` operand is not an error union", .{});
        const rty: Ty = expect orelse (if (isVoid(inner)) Ty.void else inner);
        if (isVoid(inner)) {
            const t = try self.tmp("z_ce");
            try self.line(buf, "uint32_t {s} = {s};", .{ t, v.text });
            try self.line(buf, "if ({s} != 0u) {{", .{t});
            self.indent += 1;
            try self.pushScope();
            if (binding) |bn| {
                const bc = try self.cIdent(bn);
                try self.line(buf, "uint32_t {s} = {s};", .{ bc, t });
                try self.line(buf, "(void){s};", .{bc});
                try self.registerLocal(bn, bc, Ty.error_code, false);
            }
            _ = try self.expr(buf, handler, rty);
            self.popScope();
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const etc = try self.cType(v.ty);
        const t = try self.tmp("z_ce");
        try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
        const slot = try self.declareTemp(buf, rty, "z_cr");
        try self.line(buf, "if ({s}.err == 0u) {{", .{t});
        self.indent += 1;
        try self.line(buf, "{s} = {s}.val;", .{ slot, t });
        self.indent -= 1;
        try self.line(buf, "}} else {{", .{});
        self.indent += 1;
        try self.pushScope();
        if (binding) |bn| {
            const bc = try self.cIdent(bn);
            try self.line(buf, "uint32_t {s} = {s}.err;", .{ bc, t });
            try self.line(buf, "(void){s};", .{bc});
            try self.registerLocal(bn, bc, Ty.error_code, false);
        }
        const hv = try self.expr(buf, handler, rty);
        if (!isVoid(rty)) try self.line(buf, "{s} = {s};", .{ slot, hv.text });
        self.popScope();
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        return .{ .text = slot, .ty = rty };
    }

    fn orelseExpr(self: *Self, buf: *Buf, e: *const ast.Expr, operand: *const ast.Expr, fallback: *const ast.Expr, expect: ?Ty) !Val {
        const v = try self.expr(buf, operand, null);
        const inner = optInner(v.ty) orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: `orelse` operand is not an optional", .{});
        const rty: Ty = expect orelse inner;
        const optc = try self.cType(v.ty);
        const t = try self.tmp("z_or");
        try self.line(buf, "{s} {s} = {s};", .{ optc, t, v.text });
        const slot = try self.declareTemp(buf, rty, "z_ov");
        var fresh = Buf.init(self.alloc);
        const fv = try self.expr(&fresh, fallback, rty);
        if (fresh.items.len == 0) {
            try self.line(buf, "{s} = ({s}).has ? ({s}).val : ({s});", .{ slot, t, t, fv.text });
        } else {
            try self.line(buf, "if (({s}).has) {{", .{t});
            self.indent += 1;
            try self.line(buf, "{s} = ({s}).val;", .{ slot, t });
            self.indent -= 1;
            try self.line(buf, "}} else {{", .{});
            self.indent += 1;
            try self.raw(buf, fresh.items);
            try self.line(buf, "{s} = {s};", .{ slot, fv.text });
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        }
        return .{ .text = slot, .ty = rty };
    }

    fn unwrapExpr(self: *Self, buf: *Buf, e: *const ast.Expr, operand: *const ast.Expr) !Val {
        const v = try self.expr(buf, operand, null);
        const inner = optInner(v.ty) orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: `.?` operand is not an optional", .{});
        const optc = try self.cType(v.ty);
        const t = try self.tmp("z_uw");
        try self.line(buf, "{s} {s} = {s};", .{ optc, t, v.text });
        try self.line(buf, "if (!({s}).has) zrt_panic(zstr_make((const uint8_t*)\"null unwrap\", 11));", .{t});
        return .{ .text = try self.fmt("({s}).val", .{t}), .ty = inner };
    }

    fn ifExpr(self: *Self, buf: *Buf, ife: *const ast.IfExpr, expect: ?Ty) !Val {
        var rty: Ty = if (expect) |t| t else Ty.void;
        if (expect == null and ife.branches.len > 0) {
            rty = try self.inferBlockTy(ife.branches[0].then);
        }
        if (isVoid(rty)) {
            try self.emitIfChain(buf, ife, 0, null, Ty.void);
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const slot = try self.declareTemp(buf, rty, "z_ifr");
        try self.emitIfChain(buf, ife, 0, slot, rty);
        return .{ .text = slot, .ty = rty };
    }

    fn emitIfChain(self: *Self, buf: *Buf, ife: *const ast.IfExpr, idx: usize, slot: ?[]const u8, rty: Ty) !void {
        if (idx >= ife.branches.len) {
            if (ife.else_block) |eb| try self.blockScoped(buf, eb, rty, false, slot);
            return;
        }
        const br = ife.branches[idx];
        var cb = Buf.init(self.alloc);
        if (br.capture) |cname| {
            const cv = try self.expr(&cb, br.cond, null);
            const inner = optInner(cv.ty) orelse Ty.unknown;
            const oct = try self.cType(cv.ty);
            const otmp = try self.tmp("z_oc");
            try self.line(&cb, "{s} {s} = {s};", .{ oct, otmp, cv.text });
            try self.line(&cb, "if ({s}.has) {{", .{otmp});
            try self.raw(buf, cb.items);
            self.indent += 1;
            try self.pushScope();
            const ccap = try self.cType(inner);
            const ccname = try self.cIdent(cname);
            try self.line(buf, "{s} {s} = {s}.val;", .{ ccap, ccname, otmp });
            try self.line(buf, "(void){s};", .{ccname});
            try self.registerLocal(cname, ccname, inner, false);
            try self.blockScoped(buf, br.then, rty, false, slot);
            self.popScope();
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        } else {
            const cv = try self.expr(&cb, br.cond, Ty.bool_);
            try self.raw(buf, cb.items);
            try self.line(buf, "if ({s}) {{", .{cv.text});
            self.indent += 1;
            try self.blockScoped(buf, br.then, rty, false, slot);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        }
        if (idx + 1 < ife.branches.len or ife.else_block != null) {
            try self.line(buf, "else {{", .{});
            self.indent += 1;
            try self.emitIfChain(buf, ife, idx + 1, slot, rty);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        }
    }

    fn matchExpr(self: *Self, buf: *Buf, m: *const ast.MatchExpr, expect: ?Ty) !Val {
        const subj = try self.expr(buf, m.subject, null);
        const subj_ty = subj.ty;
        const stc = try self.cType(subj_ty);
        const stmp = try self.tmp("z_ms");
        try self.line(buf, "{s} {s} = {s};", .{ stc, stmp, subj.text });
        try self.line(buf, "(void){s};", .{stmp});
        const en = self.enumForTy(subj_ty);
        var rty: Ty = if (expect) |t| t else Ty.void;
        if (expect == null and m.arms.len > 0) rty = try self.inferBlockTy(m.arms[0].body);
        var slot: ?[]const u8 = null;
        if (!isVoid(rty)) slot = try self.declareTemp(buf, rty, "z_mr");
        // RFC-0002 §C.3: an error-value `match` over a concrete set is checked
        // exhaustive by the checker. When there is no `else`/wildcard arm the
        // comparison chain must not fall through: guard the unknown-code case
        // with a zero-allocation `zrt_panic` (external ABI codes).
        var has_wildcard = false;
        for (m.arms) |arm| switch (arm.pattern) {
            .bind, .wildcard => has_wildcard = true,
            else => {},
        };
        const err_guard: ?[]const u8 = if (isErrCodeTy(subj_ty) and !has_wildcard)
            "error-set match: unreachable error code"
        else
            null;
        try self.emitMatchChain(buf, m, 0, stmp, subj_ty, en, slot, rty, err_guard);
        if (slot) |s| return .{ .text = s, .ty = rty };
        return .{ .text = "((void)0)", .ty = Ty.void };
    }

    fn emitMatchChain(self: *Self, buf: *Buf, m: *const ast.MatchExpr, idx: usize, stmp: []const u8, subj_ty: Ty, en: ?*EnumInfoC, slot: ?[]const u8, rty: Ty, err_guard: ?[]const u8) !void {
        if (idx >= m.arms.len) {
            if (err_guard) |msg| {
                try self.line(buf, "zrt_panic(zstr_make((const uint8_t*)\"{s}\", {d}));", .{ msg, msg.len });
            }
            return;
        }
        const arm = m.arms[idx];
        var cond: ?[]const u8 = null;
        switch (arm.pattern) {
            .variant => |p| {
                if (isErrCodeTy(subj_ty)) {
                    if (p.binding != null) {
                        return self.cgErr("E0901", p.span, "codegen: error-set variants have no payload binding in M2-1", .{});
                    }
                    _ = try self.errorCodeOf(p.name); // ensure Z_ERR_<name> is defined
                    cond = try self.fmt("({s}) == Z_ERR_{s}", .{ stmp, try self.sanitize(p.name) });
                } else {
                    const en_info = en orelse
                        return self.cgErr("E0901", p.span, "codegen: variant pattern on a non-enum subject", .{});
                    const vidx = en_info.variantIndex(p.name) orelse
                        return self.cgErr("E0901", p.span, "codegen: enum '{s}' has no variant '{s}'", .{ en_info.name, p.name });
                    const v = en_info.variants[vidx];
                    cond = try self.fmt("({s}).tag == {s}_{s}", .{ stmp, en_info.c_name, try self.sanitize(v.name) });
                }
            },
            .bind, .wildcard => cond = null,
            .int_lit => |p| {
                if (isErrCodeTy(subj_ty)) {
                    return self.cgErr("E0901", p.span, "codegen: only `.variant` patterns can match an error set value", .{});
                }
                cond = try self.fmt("({s}) == ({d})", .{ stmp, p.value });
            },
            .bool_lit => |p| {
                if (isErrCodeTy(subj_ty)) {
                    return self.cgErr("E0901", p.span, "codegen: only `.variant` patterns can match an error set value", .{});
                }
                cond = if (p.value) try self.fmt("({s})", .{stmp}) else try self.fmt("(!({s}))", .{stmp});
            },
            .string_lit => |p| {
                if (isErrCodeTy(subj_ty)) {
                    return self.cgErr("E0901", p.span, "codegen: only `.variant` patterns can match an error set value", .{});
                }
                const lit = try self.strVal(p.text);
                cond = try self.fmt("zrt_str_eq(({s}), {s})", .{ stmp, lit.text });
            },
        }
        if (cond == null) {
            try self.emitMatchArmBody(buf, arm, en, stmp, slot, rty);
            return;
        }
        try self.line(buf, "if ({s}) {{", .{cond.?});
        self.indent += 1;
        try self.emitMatchArmBody(buf, arm, en, stmp, slot, rty);
        self.indent -= 1;
        try self.line(buf, "}} else {{", .{});
        self.indent += 1;
        try self.emitMatchChain(buf, m, idx + 1, stmp, subj_ty, en, slot, rty, err_guard);
        self.indent -= 1;
        try self.line(buf, "}}", .{});
    }

    fn emitMatchArmBody(self: *Self, buf: *Buf, arm: ast.MatchExpr.Arm, en: ?*EnumInfoC, stmp: []const u8, slot: ?[]const u8, rty: Ty) !void {
        try self.pushScope();
        switch (arm.pattern) {
            .variant => |p| {
                if (p.binding) |bn| {
                    if (en) |ei| {
                        if (ei.variantIndex(p.name)) |vidx| {
                            if (ei.variants[vidx].payload) |pty| {
                                const pc = try self.cType(pty);
                                const bc = try self.cIdent(bn);
                                try self.line(buf, "{s} {s} = ({s}).u.{s};", .{ pc, bc, stmp, try self.cIdent(p.name) });
                                try self.line(buf, "(void){s};", .{bc});
                                try self.registerLocal(bn, bc, pty, false);
                            }
                        }
                    }
                }
            },
            else => {},
        }
        try self.blockScoped(buf, arm.body, rty, false, slot);
        self.popScope();
    }

    // -- calls --------------------------------------------------------------

    fn callExpr(self: *Self, buf: *Buf, call_expr: *const ast.Expr, callee: *const ast.Expr, args: []const *ast.Expr) !Val {
        // RFC-0004: monomorphized call sites are keyed by the call expression;
        // resolve them through `fn_sigs` by mangled name instead of source name.
        if (self.program) |p| {
            if (p.mangledCall(call_expr)) |mangled| {
                const info = self.ensureInstFn(mangled) orelse
                    return self.cgErr("E0901", ast.exprSpan(callee), "codegen: no instantiation for mangled call '{s}'", .{mangled});
                // RFC-0005: an instantiated aggregate method call may also be
                // keyed by mangled name ("Box$i32.get"); pass the receiver.
                if (info.is_method) {
                    if (callee.* != .field) {
                        return self.cgErr("E0901", ast.exprSpan(callee), "codegen: instance method '{s}' needs a receiver", .{mangled});
                    }
                    const recv = try self.expr(buf, callee.field.obj, null);
                    const via_ptr = switch (recv.ty) {
                        .ptr, .raw_ptr => true,
                        else => false,
                    };
                    return self.maybeAutoTry(buf, try self.emitCall(buf, info, .{ .recv = recv, .via_ptr = via_ptr }, args, callee));
                }
                // Plain instantiated free function (works for module-qualified
                // `m.f(...)` too: no receiver is passed).
                return self.maybeAutoTry(buf, try self.emitCall(buf, info, null, args, callee));
            }
        }
        switch (callee.*) {
            .ident => |x| {
                if (self.resolveFn(self.cur_module, x.name)) |f| {
                    if (f.decl.generics.len != 0) {
                        return self.cgErr("E0901", x.span, "codegen: generic function '{s}' called without a monomorphization mapping (checker bug)", .{x.name});
                    }
                    return self.maybeAutoTry(buf, try self.emitCall(buf, f, null, args, callee));
                }
                return self.cgErr("E0901", x.span, "codegen: call to unresolved function '{s}'", .{x.name});
            },
            .field => |x| {
                if (x.obj.* == .ident) {
                    const obj_ident = x.obj.ident;
                    if (self.lookupLocal(obj_ident.name) == null) {
                        if (self.resolveAlias(self.cur_module, obj_ident.name)) |target| {
                            if (self.resolveModuleFn(target, x.name)) |f| {
                                if (f.decl.generics.len != 0) {
                                    return self.cgErr("E0901", ast.exprSpan(callee), "codegen: generic function '{s}' called without a monomorphization mapping (checker bug)", .{x.name});
                                }
                                return self.maybeAutoTry(buf, try self.emitCall(buf, f, null, args, callee));
                            }
                        }
                    }
                }
                const recv = try self.expr(buf, x.obj, null);
                var recv_ty = recv.ty;
                var via_ptr = false;
                switch (recv_ty) {
                    .ptr => |p| {
                        recv_ty = p.child.*;
                        via_ptr = true;
                    },
                    .raw_ptr => |p| {
                        recv_ty = p.child.*;
                        via_ptr = true;
                    },
                    else => {},
                }
                const method = self.resolveMethod(recv_ty, x.name) orelse
                    return self.cgErr("E0901", ast.exprSpan(callee), "codegen: no method '{s}' for receiver (checker should have caught this)", .{x.name});
                return self.maybeAutoTry(buf, try self.emitCall(buf, method, .{ .recv = recv, .via_ptr = via_ptr }, args, callee));
            },
            else => return self.cgErr("E0901", ast.exprSpan(callee), "codegen: unsupported call target in M1", .{}),
        }
    }

    const RecvArg = struct {
        recv: Val,
        via_ptr: bool,
    };

    fn emitCall(self: *Self, buf: *Buf, f: *FnInfo, maybe_recv: ?RecvArg, args: []const *ast.Expr, at: *const ast.Expr) !Val {
        var out = Buf.init(self.alloc);
        try out.appendSlice(f.c_name);
        try out.append('(');
        var first = true;
        var arg_idx: usize = 0;
        for (f.params) |p| {
            if (p.is_self) {
                const recv = maybe_recv orelse
                    return self.cgErr("E0901", ast.exprSpan(at), "codegen: method '{s}' needs a receiver", .{f.decl.name});
                const self_arg = try self.selfArgText(buf, p.ty, recv);
                if (!first) try out.appendSlice(", ");
                try out.appendSlice(self_arg);
                first = false;
                continue;
            }
            if (arg_idx >= args.len) {
                return self.cgErr("E0901", ast.exprSpan(at), "codegen: too few arguments for '{s}'", .{f.decl.name});
            }
            const raw_arg = try self.expr(buf, args[arg_idx], p.ty);
            const av = try self.coerce(raw_arg, p.ty);
            arg_idx += 1;
            if (!first) try out.appendSlice(", ");
            try out.appendSlice(av.text);
            first = false;
        }
        if (arg_idx != args.len) {
            return self.cgErr("E0901", ast.exprSpan(at), "codegen: too many arguments for '{s}'", .{f.decl.name});
        }
        try out.append(')');
        return .{ .text = out.items, .ty = f.ret };
    }

    fn selfArgText(self: *Self, buf: *Buf, self_ty: Ty, recv: RecvArg) ![]const u8 {
        const wants_ptr = isPtrLike(self_ty);
        if (recv.via_ptr) return recv.recv.text;
        if (wants_ptr) {
            if (recv.recv.lvalue) {
                return self.fmt("&({s})", .{recv.recv.text});
            }
            const agg = self.aggForTy(recv.recv.ty);
            const tc = if (agg) |a| a.c_name else try self.cType(recv.recv.ty);
            const t = try self.tmp("z_self");
            try self.line(buf, "{s} {s} = {s};", .{ tc, t, recv.recv.text });
            return self.fmt("&{s}", .{t});
        }
        return recv.recv.text;
    }

    // -- builtins -----------------------------------------------------------

    fn builtinExpr(self: *Self, buf: *Buf, name: []const u8, args: []const *ast.Expr, span: diag.Span, expect: ?Ty) !Val {
        _ = expect;
        if (std.mem.eql(u8, name, "@print") or std.mem.eql(u8, name, "@println")) {
            if (args.len != 1) return self.cgErr("E0901", span, "codegen: {s} takes exactly 1 argument", .{name});
            const v = try self.expr(buf, args[0], Ty.str);
            const fn_name: []const u8 = if (std.mem.eql(u8, name, "@print")) "zrt_print" else "zrt_println";
            return .{ .text = try self.fmt("{s}({s})", .{ fn_name, v.text }), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@print_i")) {
            const v = try self.expr(buf, args[0], Ty{ .int = .{ .bits = 64, .signed = true } });
            return .{ .text = try self.fmt("zrt_print_i((int64_t)({s}))", .{v.text}), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@print_u")) {
            const v = try self.expr(buf, args[0], Ty{ .int = .{ .bits = 64, .signed = false } });
            return .{ .text = try self.fmt("zrt_print_u((uint64_t)({s}))", .{v.text}), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@print_f")) {
            const v = try self.expr(buf, args[0], Ty{ .float = 64 });
            return .{ .text = try self.fmt("zrt_print_f((double)({s}))", .{v.text}), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@print_b")) {
            const v = try self.expr(buf, args[0], Ty.bool_);
            return .{ .text = try self.fmt("zrt_print_b((bool)({s}))", .{v.text}), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@print_ch")) {
            const v = try self.expr(buf, args[0], Ty.char_);
            return .{ .text = try self.fmt("zrt_print_ch((char)({s}))", .{v.text}), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@panic")) {
            const v = try self.expr(buf, args[0], Ty.str);
            return .{ .text = try self.fmt("zrt_panic({s})", .{v.text}), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@exit")) {
            const v = try self.expr(buf, args[0], i32Ty());
            try self.line(buf, "exit((int)({s}));", .{v.text});
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@alloc")) {
            if (args.len != 1) return self.cgErr("E0901", span, "codegen: @alloc takes 1 argument", .{});
            const n = try self.expr(buf, args[0], usizeTy());
            const u8ty = Ty{ .int = .{ .bits = 8, .signed = false } };
            const alloc_ty = Ty{ .error_union = try self.mk(Ty{ .many_ptr = try self.mk(u8ty) }) };
            const etc = try self.cType(alloc_ty);
            const t = try self.tmp("z_al");
            try self.line(buf, "{s} {s} = {{0}};", .{ etc, t });
            try self.line(buf, "{{ void* _z_p = zrt_alloc((size_t)({s}));", .{n.text});
            self.indent += 1;
            try self.line(buf, "{s}.err = (_z_p != NULL) ? 0u : ZRT_ERR_OUT_OF_MEMORY;", .{t});
            try self.line(buf, "{s}.val = (uint8_t*)_z_p;", .{t});
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = t, .ty = alloc_ty };
        }
        if (std.mem.eql(u8, name, "@free")) {
            if (args.len != 2) return self.cgErr("E0901", span, "codegen: @free takes 2 arguments", .{});
            const pv = try self.expr(buf, args[0], null);
            const lv = try self.expr(buf, args[1], usizeTy());
            try self.line(buf, "zrt_free((void*)({s}), (size_t)({s}));", .{ pv.text, lv.text });
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@len")) {
            if (args.len != 1) return self.cgErr("E0901", span, "codegen: @len takes 1 argument", .{});
            const v = try self.expr(buf, args[0], null);
            switch (v.ty) {
                .array => |a| return .{ .text = try self.fmt("((size_t){d})", .{a.len}), .ty = usizeTy() },
                .many_ptr => return self.cgErr("E0901", span, "codegen: @len on a many-pointer is not supported in M1", .{}),
                else => return .{ .text = try self.fmt("((size_t)({s}).len)", .{v.text}), .ty = usizeTy() },
            }
        }
        if (std.mem.eql(u8, name, "@sizeOf")) {
            if (args.len != 1) return self.cgErr("E0901", span, "codegen: @sizeOf takes 1 argument", .{});
            const v = try self.expr(buf, args[0], null);
            return .{ .text = try self.fmt("((size_t)sizeof({s}))", .{v.text}), .ty = usizeTy() };
        }
        return self.cgErr("E0901", span, "codegen: unknown builtin '{s}' (M1 §7)", .{name});
    }

    // =========================================================================
    // Statements
    // =========================================================================

    fn stmt(self: *Self, buf: *Buf, s: *const ast.Stmt, auto_try: bool) anyerror!void {
        try self.emitLineDirective(buf, ast.stmtSpan(s).line);
        switch (s.*) {
            .let_decl => |x| {
                const declared_ty: ?Ty = if (x.ty) |tr| try self.tyFromRef(tr) else null;
                var ty: Ty = declared_ty orelse Ty.unknown;
                var initv: ?Val = null;
                if (x.init) |init_e| {
                    initv = try self.expr(buf, init_e, declared_ty);
                    if (isUnknown(ty)) ty = initv.?.ty;
                }
                const cty = try self.cType(ty);
                const cname = try self.cIdent(x.name);
                if (initv) |v| {
                    const cv = try self.coerce(v, ty);
                    try self.line(buf, "{s} {s} = {s};", .{ cty, cname, cv.text });
                } else {
                    try self.line(buf, "{s} {s} = {{0}};", .{ cty, cname });
                }
                // Unused locals are reported by `z lint` (L0003); do not leak
                // that into the generated C's warning stream.
                try self.line(buf, "(void){s};", .{cname});
                try self.registerLocal(x.name, cname, ty, x.is_var);
            },
            .expr_stmt => |x| {
                const v = try self.expr(buf, x.expr, null);
                if (auto_try and isErrorUnion(v.ty)) {
                    try self.propagate(buf, v);
                } else {
                    try self.line(buf, "(void)({s});", .{v.text});
                }
            },
            .assign => |x| {
                const target = try self.expr(buf, x.target, null);
                const raw_val = try self.expr(buf, x.value, if (isUnknown(target.ty)) null else target.ty);
                const val = try self.coerce(raw_val, target.ty);
                if (x.op == .assign) {
                    try self.line(buf, "{s} = {s};", .{ target.text, val.text });
                } else {
                    try self.compoundAssign(buf, target, x.op, val);
                }
            },
            .return_stmt => |x| {
                if (x.value) |ve| {
                    const inner = errInner(self.fn_ret);
                    var expect_ty: ?Ty = null;
                    if (inner) |i| {
                        if (!isVoid(i)) expect_ty = i;
                    } else if (!isVoid(self.fn_ret)) {
                        expect_ty = self.fn_ret;
                    }
                    const v = try self.expr(buf, ve, expect_ty);
                    try self.emitReturnValue(buf, v);
                } else {
                    try self.emitDefersAll(buf);
                    switch (self.fn_ret) {
                        .error_union => |inner| {
                            if (isVoid(inner.*)) {
                                try self.line(buf, "return 0;", .{});
                            } else {
                                const rc = try self.cType(self.fn_ret);
                                try self.line(buf, "return ({s}){{0}};", .{rc});
                            }
                        },
                        .void => try self.line(buf, "return;", .{}),
                        else => return self.cgErr("E0901", x.span, "codegen: `return` without a value in a non-void function", .{}),
                    }
                }
            },
            .break_stmt => |x| {
                try self.emitDefersLoop(buf);
                try self.line(buf, "break;", .{});
                _ = x;
            },
            .continue_stmt => {
                try self.emitDefersLoop(buf);
                try self.line(buf, "continue;", .{});
            },
            .defer_stmt => |x| {
                var db = Buf.init(self.alloc);
                const saved = self.indent;
                self.indent = 1;
                try self.stmt(&db, x.body, false);
                self.indent = saved;
                try self.defer_stack.append(.{ .scope = self.scope_seq, .code = try self.alloc.dupe(u8, db.items) });
            },
            .while_stmt => |x| {
                var cb = Buf.init(self.alloc);
                const cv = try self.expr(&cb, x.cond, Ty.bool_);
                if (cb.items.len == 0) {
                    try self.line(buf, "while ({s}) {{", .{cv.text});
                } else {
                    try self.line(buf, "while (1) {{", .{});
                    self.indent += 1;
                    try self.raw(buf, cb.items);
                    try self.line(buf, "if (!({s})) break;", .{cv.text});
                    self.indent -= 1;
                }
                self.indent += 1;
                try self.loop_bases.append(self.defer_stack.items.len);
                try self.blockScoped(buf, x.body, null, auto_try, null);
                _ = self.loop_bases.pop();
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            .for_stmt => |x| try self.forStmt(buf, x.binding, x.iter, x.body, auto_try),
            .block_stmt => |x| try self.blockScoped(buf, x.block, null, auto_try, null),
        }
    }

    fn compoundAssign(self: *Self, buf: *Buf, target: Val, op: ast.AssignOp, val: Val) !void {
        const base: []const u8 = switch (op) {
            .add => "add",
            .sub => "sub",
            .mul => "mul",
            .div => "div",
            .mod => "rem",
            .bit_and => "bit_and",
            .bit_or => "bit_or",
            .bit_xor => "bit_xor",
            .shl => "shl",
            .shr => "shr",
            .assign => "assign",
        };
        if (op == .bit_and or op == .bit_or or op == .bit_xor) {
            const o: []const u8 = switch (op) {
                .bit_and => "&=",
                .bit_or => "|=",
                .bit_xor => "^=",
                else => unreachable,
            };
            try self.line(buf, "{s} {s} {s};", .{ target.text, o, val.text });
            return;
        }
        if (op == .shl or op == .shr) {
            if (isIntLike(target.ty)) {
                const sfx = try self.intSuffix(target.ty);
                try self.line(buf, "{s} = zrt_{s}_{s}({s}, (uint32_t)({s}));", .{ target.text, base, sfx, target.text, val.text });
                return;
            }
        }
        if (op == .add or op == .sub or op == .mul or op == .div or op == .mod) {
            if (isIntLike(target.ty)) {
                const sfx = try self.intSuffix(target.ty);
                try self.line(buf, "{s} = zrt_{s}_{s}({s}, {s});", .{ target.text, base, sfx, target.text, val.text });
                return;
            }
            const o: []const u8 = switch (op) {
                .add => "+=",
                .sub => "-=",
                .mul => "*=",
                .div => "/=",
                .mod => "%=",
                else => unreachable,
            };
            try self.line(buf, "{s} {s} {s};", .{ target.text, o, val.text });
            return;
        }
    }

    fn forStmt(self: *Self, buf: *Buf, binding: []const u8, iter: *const ast.Expr, body: *const ast.Block, auto_try: bool) !void {
        const iterv = try self.expr(buf, iter, null);
        const it_tmp = try self.tmp("z_it");
        const idx_tmp = try self.tmp("z_ix");
        const bind_c = try self.cIdent(binding);
        switch (iterv.ty) {
            .str => {
                try self.line(buf, "zstr {s} = {s};", .{ it_tmp, iterv.text });
                try self.line(buf, "size_t {s} = 0;", .{idx_tmp});
                try self.line(buf, "for (; {s} < ({s}).len; {s}++) {{", .{ idx_tmp, it_tmp, idx_tmp });
                self.indent += 1;
                try self.line(buf, "uint8_t {s} = ({s}).ptr[{s}];", .{ bind_c, it_tmp, idx_tmp });
                try self.line(buf, "(void){s};", .{bind_c});
                try self.pushScope();
                try self.registerLocal(binding, bind_c, Ty{ .int = .{ .bits = 8, .signed = false } }, false);
                try self.loop_bases.append(self.defer_stack.items.len);
                try self.blockScoped(buf, body, null, auto_try, null);
                _ = self.loop_bases.pop();
                self.popScope();
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            .slice => |elem| {
                const stc = try self.cType(iterv.ty);
                try self.line(buf, "{s} {s} = {s};", .{ stc, it_tmp, iterv.text });
                try self.line(buf, "size_t {s} = 0;", .{idx_tmp});
                try self.line(buf, "for (; {s} < ({s}).len; {s}++) {{", .{ idx_tmp, it_tmp, idx_tmp });
                self.indent += 1;
                const ec = try self.cType(elem.*);
                try self.line(buf, "{s} {s} = ({s}).ptr[{s}];", .{ ec, bind_c, it_tmp, idx_tmp });
                try self.line(buf, "(void){s};", .{bind_c});
                try self.pushScope();
                try self.registerLocal(binding, bind_c, elem.*, false);
                try self.loop_bases.append(self.defer_stack.items.len);
                try self.blockScoped(buf, body, null, auto_try, null);
                _ = self.loop_bases.pop();
                self.popScope();
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            .array => |a| {
                const atc = try self.cType(iterv.ty);
                try self.line(buf, "{s} {s} = {s};", .{ atc, it_tmp, iterv.text });
                try self.line(buf, "size_t {s} = 0;", .{idx_tmp});
                try self.line(buf, "for (; {s} < {d}; {s}++) {{", .{ idx_tmp, a.len, idx_tmp });
                self.indent += 1;
                const ec = try self.cType(a.elem.*);
                try self.line(buf, "{s} {s} = ({s}).d[{s}];", .{ ec, bind_c, it_tmp, idx_tmp });
                try self.line(buf, "(void){s};", .{bind_c});
                try self.pushScope();
                try self.registerLocal(binding, bind_c, a.elem.*, false);
                try self.loop_bases.append(self.defer_stack.items.len);
                try self.blockScoped(buf, body, null, auto_try, null);
                _ = self.loop_bases.pop();
                self.popScope();
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            else => return self.cgErr("E0901", ast.exprSpan(iter), "codegen: `for` expects a `str`, a slice or a fixed array", .{}),
        }
    }

    /// Emit a return. Semantics: the returned value is evaluated *before* the
    /// scope-exit `defer`s run, so every non-trivial value is materialised in a
    /// temp first, then defers are emitted, then the return statement.
    fn emitReturnValue(self: *Self, buf: *Buf, v: Val) !void {
        switch (self.fn_ret) {
            .void => {
                if (!isVoid(v.ty)) {
                    return self.cgErr("E0901", .{}, "codegen: returning a value from a void function", .{});
                }
                try self.line(buf, "(void)({s});", .{v.text});
                try self.emitDefersAll(buf);
                try self.line(buf, "return;", .{});
            },
            .error_union => |inner| {
                if (isErrorUnion(v.ty)) {
                    const rc = try self.cType(self.fn_ret);
                    const t = try self.tmp("z_rv");
                    try self.line(buf, "{s} {s} = {s};", .{ rc, t, v.text });
                    try self.emitDefersAll(buf);
                    try self.line(buf, "return {s};", .{t});
                    return;
                }
                if (v.ty == .error_code) {
                    const t = try self.tmp("z_rv");
                    try self.line(buf, "uint32_t {s} = {s};", .{ t, v.text });
                    try self.emitDefersAll(buf);
                    if (isVoid(inner.*)) {
                        try self.line(buf, "return {s};", .{t});
                    } else {
                        const rc = try self.cType(self.fn_ret);
                        const zi = self.zeroInitText(inner.*);
                        try self.line(buf, "return ({s}){{ .err = {s}, .val = {s} }};", .{ rc, t, zi });
                    }
                    return;
                }
                if (isVoid(inner.*)) {
                    try self.line(buf, "(void)({s});", .{v.text});
                    try self.emitDefersAll(buf);
                    try self.line(buf, "return 0;", .{});
                    return;
                }
                const ic = try self.cType(inner.*);
                const t = try self.tmp("z_rv");
                try self.line(buf, "{s} {s} = {s};", .{ ic, t, v.text });
                try self.emitDefersAll(buf);
                const rc = try self.cType(self.fn_ret);
                try self.line(buf, "return ({s}){{ .err = 0, .val = {s} }};", .{ rc, t });
            },
            .optional => |_| {
                const rc = try self.cType(self.fn_ret);
                if (v.ty == .null_ty or isOptionalTy(v.ty)) {
                    const t = try self.tmp("z_rv");
                    try self.line(buf, "{s} {s} = {s};", .{ rc, t, v.text });
                    try self.emitDefersAll(buf);
                    try self.line(buf, "return {s};", .{t});
                    return;
                }
                const inner = optInner(self.fn_ret).?;
                const ic = try self.cType(inner);
                const ti = try self.tmp("z_rvi");
                try self.line(buf, "{s} {s} = {s};", .{ ic, ti, v.text });
                try self.emitDefersAll(buf);
                try self.line(buf, "return ({s}){{ .has = true, .val = {s} }};", .{ rc, ti });
            },
            else => {
                const rc = try self.cType(self.fn_ret);
                const t = try self.tmp("z_rv");
                try self.line(buf, "{s} {s} = {s};", .{ rc, t, v.text });
                try self.emitDefersAll(buf);
                try self.line(buf, "return {s};", .{t});
            },
        }
    }

    fn emitDefersTo(self: *Self, buf: *Buf, base: usize) !void {
        var i = self.defer_stack.items.len;
        while (i > base) {
            i -= 1;
            const entry = self.defer_stack.items[i];
            try self.line(buf, "{{", .{});
            try self.raw(buf, entry.code);
            try self.line(buf, "}}", .{});
        }
    }

    fn emitDefersAll(self: *Self, buf: *Buf) !void {
        try self.emitDefersTo(buf, 0);
    }

    fn emitDefersLoop(self: *Self, buf: *Buf) !void {
        const base: usize = if (self.loop_bases.items.len != 0)
            self.loop_bases.items[self.loop_bases.items.len - 1]
        else
            0;
        try self.emitDefersTo(buf, base);
    }

    // =========================================================================
    // Function bodies and entry point
    // =========================================================================

    fn genFnBody(self: *Self, f: *FnInfo) !void {
        self.cur_module = f.module;
        self.cur_module_path = f.module_path;
        self.cur_fn = f;
        self.fn_ret = f.ret;
        self.self_ty = if (f.is_method and f.self_agg != null) Ty{ .named = f.self_agg.? } else null;
        self.scopes.clearRetainingCapacity();
        self.defer_stack.clearRetainingCapacity();
        self.loop_bases.clearRetainingCapacity();
        self.scope_seq += 1;
        self.pushScope() catch return error.OutOfMemory;
        var buf = Buf.init(self.alloc);
        self.indent = 1;
        const body = f.decl.body orelse {
            self.indent = 0;
            return;
        };
        try self.line(&buf, "#line {d} \"{s}\"", .{ f.decl.span.line, f.module_path });
        const retc = try self.cType(f.ret);
        const params = try self.cParamList(f);
        try self.line(&buf, "{s} {s}({s}) {{", .{ retc, f.c_name, params });
        for (f.params) |p| {
            try self.registerLocal(p.name, p.cname, p.ty, false);
            // Unused parameters are a user-code concern (checker/lint); do not
            // leak -Wunused-parameter into the generated C's warning stream.
            try self.line(&buf, "(void){s};", .{p.cname});
        }
        for (body.stmts) |st| try self.stmt(&buf, st, false);
        var tail_returned = false;
        if (body.tail) |tail| {
            const inner = errInner(f.ret);
            var expect_ty: ?Ty = null;
            if (inner) |i| {
                if (!isVoid(i)) expect_ty = i;
            } else if (!isVoid(f.ret)) {
                expect_ty = f.ret;
            }
            const v = try self.expr(&buf, tail, expect_ty);
            try self.emitReturnValue(&buf, v);
            tail_returned = true;
        }
        if (!tail_returned) try self.emitDefersAll(&buf);
        // C requires a return on every path; the checker guarantees real
        // returns, this only silences -Wreturn-type on fallthrough.
        switch (f.ret) {
            .void => {},
            .error_union => |inner| {
                if (isVoid(inner.*)) {
                    try self.line(&buf, "return 0;", .{});
                } else {
                    try self.line(&buf, "return ({s}){{0}};", .{retc});
                }
            },
            else => try self.line(&buf, "return ({s}){{0}};", .{retc}),
        }
        self.indent = 0;
        try self.line(&buf, "}}", .{});
        try self.bodies.append(try self.alloc.dupe(u8, buf.items));
        self.popScope();
        self.cur_fn = null;
    }

    fn findMainFn(self: *Self) ?*FnInfo {
        const main_mod = self.opts.modules[0].name;
        if (self.resolveFn(main_mod, "main")) |f| return f;
        if (self.fn_by_name.get("main")) |list| {
            for (list.items) |f| {
                if (!f.is_method) return f;
            }
        }
        return null;
    }

    fn emitErrorRegistration(self: *Self, w: anytype) !void {
        if (self.error_list.items.len == 0) return;
        try w.writeAll("static const zrt_error_entry z_error_table[] = {\n");
        var sorted = std.ArrayList(ErrEntry).init(self.alloc);
        try sorted.appendSlice(self.error_list.items);
        std.mem.sort(ErrEntry, sorted.items, {}, struct {
            fn lt(_: void, a: ErrEntry, b: ErrEntry) bool {
                return a.code < b.code;
            }
        }.lt);
        for (sorted.items) |e| {
            const lit = try self.cStringLiteral(e.name);
            try w.print("  {{ {d}u, {s} }},\n", .{ e.code, lit });
        }
        try w.writeAll("};\n");
    }

    fn genEntryPoint(self: *Self) !void {
        const w = self.output.writer();
        try self.output.appendSlice("\n/* ---- entry point ---- */\n");
        try self.emitErrorRegistration(w);
        const reg = self.error_list.items.len != 0;
        if (self.opts.test_mode) {
            try w.writeAll("int main(void) {\n");
            if (reg) try w.writeAll("  zrt_register_errors(z_error_table, sizeof(z_error_table) / sizeof(z_error_table[0]));\n");
            try w.writeAll("  int z_failed = 0;\n");
            // Only the entry module's `#[test]` functions run: imported modules
            // may ship their own tests, but `z test <file>` must not execute them.
            for (self.opts.modules[0..1]) |m| {
                for (m.file.items) |item| {
                    const fd = switch (item) {
                        .fn_decl => |x| x,
                        else => continue,
                    };
                    if (!fd.hasAttr("test")) continue;
                    const info = self.resolveModuleFn(m.name, fd.name) orelse continue;
                    const nm = try self.cStringLiteral(fd.name);
                    const cc = try self.cType(info.ret);
                    switch (info.ret) {
                        .void => {
                            try w.print("  {s}();\n  printf(\"ok   %s\\n\", {s});\n", .{ info.c_name, nm });
                        },
                        .error_union => |inner| {
                            try w.print("  {{ {s} z_r = {s}();\n", .{ cc, info.c_name });
                            if (isVoid(inner.*)) {
                                try w.print("    if (z_r != 0u) {{ printf(\"FAIL %s (error %s)\\n\", {s}, zrt_error_name(z_r)); z_failed++; }} else printf(\"ok   %s\\n\", {s}); }}\n", .{ nm, nm });
                            } else {
                                try w.print("    if (z_r.err != 0u) {{ printf(\"FAIL %s (error %s)\\n\", {s}, zrt_error_name(z_r.err)); z_failed++; }} else printf(\"ok   %s\\n\", {s}); }}\n", .{ nm, nm });
                            }
                        },
                        else => {
                            try w.print("  {{ {s} z_r = {s}(); (void)z_r; printf(\"ok   %s\\n\", {s}); }}\n", .{ cc, info.c_name, nm });
                        },
                    }
                }
            }
            try w.writeAll("  zrt_flush();\n  return z_failed == 0 ? 0 : 1;\n}\n");
            return;
        }
        const main_fn = self.findMainFn() orelse {
            return self.cgErr("E0901", .{}, "codegen: no entry point `fn main` in the compilation unit", .{});
        };
        try w.writeAll("int main(int argc, char **argv) {\n  (void)argc;\n  (void)argv;\n");
        if (reg) try w.writeAll("  zrt_register_errors(z_error_table, sizeof(z_error_table) / sizeof(z_error_table[0]));\n");
        switch (main_fn.ret) {
            .void => try w.print("  {s}();\n", .{main_fn.c_name}),
            .error_union => |inner| {
                if (isVoid(inner.*)) {
                    try w.print("  {{ uint32_t z_rc = {s}(); if (z_rc != 0u) {{ zrt_uncaught_error(z_rc); return 1; }} }}\n", .{main_fn.c_name});
                } else {
                    const rc = try self.cType(main_fn.ret);
                    try w.print("  {{ {s} z_rc = {s}(); if (z_rc.err != 0u) {{ zrt_uncaught_error(z_rc.err); return 1; }} }}\n", .{ rc, main_fn.c_name });
                }
            },
            else => try w.print("  (void){s}();\n", .{main_fn.c_name}),
        }
        try w.writeAll("  zrt_flush();\n  return 0;\n}\n");
    }

    // ==== end of struct methods ====
};

fn isPrimitiveName(name: []const u8) bool {
    const names = [_][]const u8{
        "void", "bool",   "char", "str",    "i8", "i16", "i32", "i64",
        "u8",   "u16",    "u32",  "u64",    "isize", "usize", "f32", "f64",
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn isIntLike(t: Ty) bool {
    return switch (t) {
        .int, .char_ => true,
        else => false,
    };
}

fn isFloatLike(t: Ty) bool {
    return switch (t) {
        .float => true,
        else => false,
    };
}

fn isUnknown(t: Ty) bool {
    return switch (t) {
        .unknown => true,
        else => false,
    };
}

fn isErrCodeTy(t: Ty) bool {
    return switch (t) {
        .error_code => true,
        else => false,
    };
}

fn isOptionalTy(t: Ty) bool {
    return switch (t) {
        .optional => true,
        else => false,
    };
}

fn isStrLikeFree(t: Ty) bool {
    return switch (t) {
        .str => true,
        else => false,
    };
}

fn isCKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "auto",     "break",  "case",     "char",   "const",    "continue",
        "default",  "do",     "double",   "else",   "enum",     "extern",
        "float",    "for",    "goto",     "if",     "inline",   "int",
        "long",     "register", "restrict", "return", "short",  "signed",
        "sizeof",   "static", "struct",   "switch", "typedef",  "union",
        "unsigned", "void",   "volatile", "while",  "bool",     "true",
        "false",    "NULL",   "main",
    };
    for (kws) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

// ===========================================================================
// Tests — AST is built by hand so these run without the parser/checker.
// Golden tests assert emitted C; integration tests compile the emitted C with
// `zig cc` against runtime/zrt.c and run the binary (skipped when the runtime
// cannot be located, e.g. when `zig test` is run outside the repo root).
// ===========================================================================

const testing = std.testing;

const TestMethod = struct {
    name: []const u8,
    decl: *const ast.FnDecl,
};

const TestBuilder = struct {
    arena: std.heap.ArenaAllocator,
    alloc: std.mem.Allocator,

    fn init(self: *TestBuilder) void {
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.alloc = self.arena.allocator();
    }

    fn deinit(self: *TestBuilder) void {
        self.arena.deinit();
    }

    fn e(self: *TestBuilder, v: ast.Expr) *ast.Expr {
        const p = self.alloc.create(ast.Expr) catch unreachable;
        p.* = v;
        return p;
    }

    fn intLit(self: *TestBuilder, text: []const u8) *ast.Expr {
        return self.e(.{ .int_lit = .{ .text = text, .span = .{} } });
    }

    fn strLit(self: *TestBuilder, text: []const u8) *ast.Expr {
        return self.e(.{ .string_lit = .{ .text = text, .span = .{} } });
    }

    fn ident(self: *TestBuilder, name: []const u8) *ast.Expr {
        return self.e(.{ .ident = .{ .name = name, .span = .{} } });
    }

    fn selfRef(self: *TestBuilder) *ast.Expr {
        return self.e(.{ .self_ref = .{ .span = .{} } });
    }

    fn field(self: *TestBuilder, obj: *ast.Expr, name: []const u8) *ast.Expr {
        return self.e(.{ .field = .{ .obj = obj, .name = name, .span = .{} } });
    }

    fn binary(self: *TestBuilder, op: ast.BinaryOp, lhs: *ast.Expr, rhs: *ast.Expr) *ast.Expr {
        return self.e(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs, .span = .{} } });
    }

    fn call(self: *TestBuilder, callee: *ast.Expr, args: []const *ast.Expr) *ast.Expr {
        return self.e(.{ .call = .{ .callee = callee, .args = args, .span = .{} } });
    }

    fn builtin(self: *TestBuilder, name: []const u8, args: []const *ast.Expr) *ast.Expr {
        return self.e(.{ .builtin = .{ .name = name, .args = args, .span = .{} } });
    }

    fn cast(self: *TestBuilder, operand: *ast.Expr, ty: *ast.TypeRef) *ast.Expr {
        return self.e(.{ .cast = .{ .operand = operand, .ty = ty, .span = .{} } });
    }

    fn enumLit(self: *TestBuilder, name: []const u8, payload: ?*ast.Expr) *ast.Expr {
        return self.e(.{ .enum_lit = .{ .name = name, .payload = payload, .span = .{} } });
    }

    fn structInit(self: *TestBuilder, type_name: []const u8, fields: []const ast.FieldInit) *ast.Expr {
        return self.e(.{ .struct_init = .{ .type_name = type_name, .fields = fields, .span = .{} } });
    }

    fn s(self: *TestBuilder, v: ast.Stmt) *ast.Stmt {
        const p = self.alloc.create(ast.Stmt) catch unreachable;
        p.* = v;
        return p;
    }

    fn letStmt(self: *TestBuilder, name: []const u8, ty: ?*ast.TypeRef, init_e: ?*ast.Expr, is_var: bool) *ast.Stmt {
        return self.s(.{ .let_decl = .{ .name = name, .ty = ty, .init = init_e, .is_var = is_var, .span = .{} } });
    }

    fn exprStmt(self: *TestBuilder, expr: *ast.Expr) *ast.Stmt {
        return self.s(.{ .expr_stmt = .{ .expr = expr, .span = .{} } });
    }

    fn assignStmt(self: *TestBuilder, target: *ast.Expr, op: ast.AssignOp, value: *ast.Expr) *ast.Stmt {
        return self.s(.{ .assign = .{ .target = target, .op = op, .value = value, .span = .{} } });
    }

    fn retStmt(self: *TestBuilder, value: ?*ast.Expr) *ast.Stmt {
        return self.s(.{ .return_stmt = .{ .value = value, .span = .{} } });
    }

    fn whileStmt(self: *TestBuilder, cond: *ast.Expr, body: *ast.Block) *ast.Stmt {
        return self.s(.{ .while_stmt = .{ .cond = cond, .body = body, .span = .{} } });
    }

    fn block(self: *TestBuilder, stmts: []const *ast.Stmt, tail: ?*ast.Expr) *ast.Block {
        const p = self.alloc.create(ast.Block) catch unreachable;
        p.* = .{ .stmts = stmts, .tail = tail, .span = .{} };
        return p;
    }

    fn namedTy(self: *TestBuilder, name: []const u8) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .named = .{ .name = name } };
        return p;
    }

    fn namedTyArgs(self: *TestBuilder, name: []const u8, args: []const *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .named = .{ .name = name, .args = args } };
        return p;
    }

    fn ptrTy(self: *TestBuilder, child: *ast.TypeRef, mutable: bool) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .ptr = .{ .child = child, .mutable = mutable } };
        return p;
    }

    fn errUnionTy(self: *TestBuilder, child: *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .error_union = child };
        return p;
    }

    fn fnDeclPtr(
        self: *TestBuilder,
        name: []const u8,
        params: []const ast.Param,
        ret: ?*ast.TypeRef,
        body: *ast.Block,
        attrs: []const []const u8,
    ) *ast.FnDecl {
        const p = self.alloc.create(ast.FnDecl) catch unreachable;
        p.* = .{
            .name = name,
            .params = params,
            .ret = ret,
            .body = body,
            .attrs = attrs,
            .span = .{},
        };
        return p;
    }

    fn structDecl(self: *TestBuilder, name: []const u8, fields: []const ast.FieldDecl, methods: []const *ast.FnDecl) *ast.StructDecl {
        const p = self.alloc.create(ast.StructDecl) catch unreachable;
        p.* = .{
            .kind = .struct_,
            .name = name,
            .fields = fields,
            .methods = methods,
            .span = .{},
        };
        return p;
    }

    fn boolLit(self: *TestBuilder, value: bool) *ast.Expr {
        return self.e(.{ .bool_lit = .{ .value = value, .span = .{} } });
    }

    /// RFC-0002: `Set!T` type reference.
    fn errSetTy(self: *TestBuilder, set: []const u8, payload: *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .error_set_union = .{ .set = set, .payload = payload } };
        return p;
    }

    /// Build a `types.AggregateInfo` for a generic aggregate instance.
    fn aggInfo(
        self: *TestBuilder,
        name: []const u8,
        fields: []const types.FieldInfo,
        method_pairs: []const TestMethod,
    ) !*types.AggregateInfo {
        const info = try self.alloc.create(types.AggregateInfo);
        var methods = std.StringHashMap(*const ast.FnDecl).init(self.alloc);
        for (method_pairs) |mp| try methods.put(mp.name, mp.decl);
        info.* = .{
            .name = name,
            .kind = .struct_,
            .fields = fields,
            .methods = methods,
            .generics = &.{},
        };
        return info;
    }

    fn errSetDecl(self: *TestBuilder, name: []const u8, variants: []const []const u8) *ast.ErrorSetDecl {
        const p = self.alloc.create(ast.ErrorSetDecl) catch unreachable;
        const vs = self.alloc.alloc(ast.ErrorVariant, variants.len) catch unreachable;
        for (variants, 0..) |v, i| vs[i] = .{ .name = v, .span = .{} };
        p.* = .{ .name = name, .variants = vs, .span = .{} };
        return p;
    }

    fn enumDecl(self: *TestBuilder, name: []const u8, variants: []const ast.EnumVariant) *ast.EnumDecl {
        const p = self.alloc.create(ast.EnumDecl) catch unreachable;
        p.* = .{
            .name = name,
            .variants = variants,
            .span = .{},
        };
        return p;
    }

    fn file(self: *TestBuilder, items: []const ast.Item) *ast.File {
        const p = self.alloc.create(ast.File) catch unreachable;
        p.* = .{ .module = "main", .imports = &.{}, .items = items, .span = .{} };
        return p;
    }

    fn emitProgram(self: *TestBuilder, f: *const ast.File) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        try emit(self.alloc, .{
            .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
        }, out.writer());
        return out.items;
    }

    /// Emit with a checked `types.Program` (type oracle + instantiations).
    fn emitProgramWithProgram(self: *TestBuilder, f: *const ast.File, prog: *const types.Program) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        try emit(self.alloc, .{
            .program = prog,
            .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
        }, out.writer());
        return out.items;
    }

    // -- compile & run the emitted C with zig cc + runtime/zrt.c ------------

    fn findZig(self: *TestBuilder) ?[]const u8 {
        _ = self;
        if (std.process.getEnvVarOwned(testing.allocator, "ZIG")) |z| {
            return z;
        } else |_| {}
        const known = "/home/ZLanguage/.toolchain/bin/zig";
        std.fs.accessAbsolute(known, .{}) catch return null;
        return known;
    }

    fn compileRun(self: *TestBuilder, c_source: []const u8, expected_stdout: []const u8) !void {
        std.fs.cwd().access("runtime/zrt.c", .{}) catch return error.SkipZigTest;
        const zig = self.findZig() orelse return error.SkipZigTest;
        const stamp = std.time.nanoTimestamp();
        const dir = try std.fmt.allocPrint(self.alloc, "/tmp/zcg_test_{d}", .{stamp});
        try std.fs.makeDirAbsolute(dir);
        const c_path = try std.fmt.allocPrint(self.alloc, "{s}/program.c", .{dir});
        {
            var f = try std.fs.createFileAbsolute(c_path, .{});
            defer f.close();
            try f.writeAll(c_source);
        }
        const exe_path = try std.fmt.allocPrint(self.alloc, "{s}/program", .{dir});
        const compile_argv = [_][]const u8{
            zig,   "cc",     "-std=c11", "-O1",       "-I", "runtime",
            c_path, "runtime/zrt.c", "-o",           exe_path,
        };
        const comp = try std.process.Child.run(.{
            .allocator = self.alloc,
            .argv = &compile_argv,
            .max_output_bytes = 16 * 1024 * 1024,
        });
        switch (comp.term) {
            .Exited => |code| {
                if (code != 0) {
                    std.debug.print("\n=== generated C (compile failed) ===\n{s}\n=== compiler stderr ===\n{s}\n", .{ c_source, comp.stderr });
                    return error.TestUnexpectedResult;
                }
            },
            else => return error.TestUnexpectedResult,
        }
        const run = try std.process.Child.run(.{
            .allocator = self.alloc,
            .argv = &[_][]const u8{exe_path},
            .max_output_bytes = 16 * 1024 * 1024,
        });
        switch (run.term) {
            .Exited => |code| {
                if (code != 0) {
                    std.debug.print("\n=== program failed (exit {d}) ===\nstdout:\n{s}\nstderr:\n{s}\n=== C ===\n{s}\n", .{ code, run.stdout, run.stderr, c_source });
                    return error.TestUnexpectedResult;
                }
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqualStrings(expected_stdout, run.stdout);
    }
};

test "codegen: hello world end-to-end (emit + zig cc + run)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const body = t.block(
        &[_]*ast.Stmt{},
        t.builtin("@println", &[_]*ast.Expr{t.strLit("hello from Z")}),
    );
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{.{ .fn_decl = main }});
    const c = try t.emitProgram(f);
    try testing.expect(std.mem.indexOf(u8, c, "zrt_println") != null);
    try testing.expect(std.mem.indexOf(u8, c, "int main(int argc, char **argv)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "#line 1 \"test.z\"") != null);
    try t.compileRun(c, "hello from Z\n");
}

test "codegen: integer arithmetic, while, if/else, checked ops" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const sum = t.ident("sum");
    const i = t.ident("i");
    const while_body = t.block(&[_]*ast.Stmt{
        t.assignStmt(sum, .assign, t.binary(.add, sum, i)),
        t.assignStmt(i, .add, t.intLit("1")),
    }, null);
    const if_body = t.block(&[_]*ast.Stmt{
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("6")})),
    }, null);
    const ife = t.e(.{ .if_expr = @constCast(&ast.IfExpr{
        .branches = &[_]ast.IfExpr.Branch{.{
            .cond = t.binary(.eq, sum, t.intLit("6")),
            .capture = null,
            .then = if_body,
        }},
        .else_block = null,
        .span = .{},
    }) });
    const body = t.block(&[_]*ast.Stmt{
        t.letStmt("sum", i32t, t.intLit("0"), true),
        t.letStmt("i", i32t, t.intLit("1"), true),
        t.whileStmt(t.binary(.le, i, t.intLit("3")), while_body),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(sum, t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(ife),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{.{ .fn_decl = main }});
    const c = try t.emitProgram(f);
    try testing.expect(std.mem.indexOf(u8, c, "zrt_add_i32") != null);
    try testing.expect(std.mem.indexOf(u8, c, "while (") != null);
    try t.compileRun(c, "6\n6\n");
}

test "codegen: struct + method (static dispatch) end-to-end" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const counter_ty = t.namedTy("Counter");
    const self_param = ast.Param{
        .name = "self",
        .ty = t.ptrTy(counter_ty, true),
        .is_mut = false,
        .is_self = true,
        .span = .{},
    };
    const n_param = ast.Param{ .name = "n", .ty = t.namedTy("i32"), .span = .{} };
    const add_body = t.block(&[_]*ast.Stmt{
        t.assignStmt(
            t.field(t.selfRef(), "value"),
            .assign,
            t.binary(.add, t.field(t.selfRef(), "value"), t.ident("n")),
        ),
    }, null);
    const add_fn = t.fnDeclPtr("add", &[_]ast.Param{ self_param, n_param }, null, add_body, &[_][]const u8{});
    const struct_decl = t.structDecl("Counter", &[_]ast.FieldDecl{
        .{ .name = "value", .ty = t.namedTy("i32"), .span = .{} },
    }, &[_]*ast.FnDecl{add_fn});
    const c_ident = t.ident("c");
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("c", null, t.structInit("Counter", &[_]ast.FieldInit{
            .{ .name = "value", .value = t.intLit("0"), .span = .{} },
        }), true),
        t.exprStmt(t.call(t.field(c_ident, "add"), &[_]*ast.Expr{t.intLit("2")})),
        t.exprStmt(t.call(t.field(c_ident, "add"), &[_]*ast.Expr{t.intLit("3")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.field(c_ident, "value"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .struct_decl = struct_decl },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    try testing.expect(std.mem.indexOf(u8, c, "struct z_Counter") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_Counter_add") != null);
    try t.compileRun(c, "5\n");
}

test "codegen: enum + match with payload binding end-to-end" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const enum_decl = t.enumDecl("Op", &[_]ast.EnumVariant{
        .{ .name = "add", .payload = null, .span = .{} },
        .{ .name = "number", .payload = t.namedTy("i32"), .span = .{} },
    });
    const arm1 = ast.MatchExpr.Arm{
        .pattern = .{ .variant = .{ .name = "number", .binding = "n", .span = .{} } },
        .body = t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("n"), t.namedTy("i64"))})),
        }, null),
    };
    const arm2 = ast.MatchExpr.Arm{
        .pattern = .{ .wildcard = .{ .span = .{} } },
        .body = t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("other")})),
        }, null),
    };
    const match_e = t.e(.{ .match_expr = @constCast(&ast.MatchExpr{
        .subject = t.ident("op"),
        .arms = &[_]ast.MatchExpr.Arm{ arm1, arm2 },
        .span = .{},
    }) });
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("op", null, t.enumLit("number", t.intLit("7")), false),
        t.exprStmt(match_e),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .enum_decl = enum_decl },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    try testing.expect(std.mem.indexOf(u8, c, "z_Op_number") != null);
    try t.compileRun(c, "7\n");
}

test "codegen: error union + catch, error codes, test mode" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const safe_div_body = t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.eq, t.ident("b"), t.intLit("0")),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{
                    t.retStmt(t.ident("error.divide_by_zero")),
                }, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.binary(.div, t.ident("a"), t.ident("b"))),
    }, null);
    const safe_div = t.fnDeclPtr("safe_div", &[_]ast.Param{
        .{ .name = "a", .ty = i32t, .span = .{} },
        .{ .name = "b", .ty = i32t, .span = .{} },
    }, t.errUnionTy(i32t), safe_div_body, &[_][]const u8{});
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("r", null, t.e(.{ .catch_expr = .{
            .operand = t.call(t.ident("safe_div"), &[_]*ast.Expr{ t.intLit("10"), t.intLit("2") }),
            .binding = null,
            .handler = t.intLit("0"),
            .span = .{},
        } }), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("r"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = safe_div },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    try testing.expect(std.mem.indexOf(u8, c, "Z_ERR_divide_by_zero") != null);
    try testing.expect(std.mem.indexOf(u8, c, "zerr") == null); // typedefs are ze_*
    try testing.expect(std.mem.indexOf(u8, c, "zrt_div_i32") != null);
    try t.compileRun(c, "5\n");
}


test "codegen: concrete error sets (Set!T) + exhaustive match err (RFC-0002)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const bool_t = t.namedTy("bool");
    const i32t = t.namedTy("i32");
    const void_t = t.namedTy("void");

    // error FileError { not_found, permission_denied }
    const es_decl = t.errSetDecl("FileError", &[_][]const u8{ "not_found", "permission_denied" });

    // fn classify(fail: bool) -> FileError!i32 { if (fail) { return error.not_found; } return 7; }
    const ife = t.e(.{ .if_expr = @constCast(&ast.IfExpr{
        .branches = &[_]ast.IfExpr.Branch{.{
            .cond = t.ident("fail"),
            .capture = null,
            .then = t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.not_found"))}, null),
        }},
        .else_block = null,
        .span = .{},
    }) });
    const classify_body = t.block(&[_]*ast.Stmt{
        t.exprStmt(ife),
        t.retStmt(t.intLit("7")),
    }, null);
    const classify = t.fnDeclPtr("classify", &[_]ast.Param{
        .{ .name = "fail", .ty = bool_t, .span = .{} },
    }, t.errSetTy("FileError", i32t), classify_body, &[_][]const u8{});

    // fn ping() -> FileError!void { return; }  (Set!void == !void C ABI)
    const ping_body = t.block(&[_]*ast.Stmt{t.retStmt(null)}, null);
    const ping = t.fnDeclPtr("ping", &[_]ast.Param{}, t.errSetTy("FileError", void_t), ping_body, &[_][]const u8{});

    // let v = classify(true) catch |err| {
    //     match err {
    //         .not_found => { @println("not_found") },
    //         .permission_denied => { @println("permission_denied") },
    //     }
    //     return 0;
    // };
    const arm1 = ast.MatchExpr.Arm{
        .pattern = .{ .variant = .{ .name = "not_found", .binding = null, .span = .{} } },
        .body = t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("not_found")})),
        }, null),
    };
    const arm2 = ast.MatchExpr.Arm{
        .pattern = .{ .variant = .{ .name = "permission_denied", .binding = null, .span = .{} } },
        .body = t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("permission_denied")})),
        }, null),
    };
    const match_e = t.e(.{ .match_expr = @constCast(&ast.MatchExpr{
        .subject = t.ident("err"),
        .arms = &[_]ast.MatchExpr.Arm{ arm1, arm2 },
        .span = .{},
    }) });
    const handler_block = t.block(&[_]*ast.Stmt{
        t.exprStmt(match_e),
        t.retStmt(t.intLit("0")),
    }, null);
    const catch_e = t.e(.{ .catch_expr = .{
        .operand = t.call(t.ident("classify"), &[_]*ast.Expr{t.boolLit(true)}),
        .binding = "err",
        .handler = t.e(.{ .block = handler_block }),
        .span = .{},
    } });
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("v", null, catch_e, false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("v"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errSetTy("FileError", void_t), main_body, &[_][]const u8{});

    const f = t.file(&[_]ast.Item{
        .{ .error_set_decl = es_decl },
        .{ .fn_decl = classify },
        .{ .fn_decl = ping },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);

    // 1) Set!T maps to the same C representation as !T: zerr_T / uint32_t.
    try testing.expect(std.mem.indexOf(u8, c, "ze_int32_t") != null);
    try testing.expect(std.mem.indexOf(u8, c, "uint32_t z_ping(void);") != null);
    // 2) error-set variants become Z_ERR_<name> constants.
    try testing.expect(std.mem.indexOf(u8, c, "Z_ERR_not_found") != null);
    try testing.expect(std.mem.indexOf(u8, c, "Z_ERR_permission_denied") != null);
    // 3) match err lowers to comparison chain + zero-alloc panic guard (no else arm).
    try testing.expect(std.mem.indexOf(u8, c, "== Z_ERR_not_found") != null);
    try testing.expect(std.mem.indexOf(u8, c, "== Z_ERR_permission_denied") != null);
    try testing.expect(std.mem.indexOf(u8, c, "zrt_panic(zstr_make(") != null);
    // 4) Item.error_set_decl emits no C symbol.
    try testing.expect(std.mem.indexOf(u8, c, "z_FileError") == null);

    try t.compileRun(c, "not_found\n");
}


test "codegen: generic fn monomorphization (RFC-0004) — two instantiations" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    // Type oracle: i32 and str ids.
    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const str_id = try ctx.add(.str);
    var prog = types.Program.init(t.alloc, &ctx);

    // Cloned FnDecls produced by the checker for each instantiation.
    const clone_i32 = t.fnDeclPtr(
        "id",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("i32"), .span = .{} }},
        t.namedTy("i32"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null),
        &[_][]const u8{},
    );
    const clone_str = t.fnDeclPtr(
        "id",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("str"), .span = .{} }},
        t.namedTy("str"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null),
        &[_][]const u8{},
    );

    // Generic base declarations: must NOT be emitted (one instantiated, one not).
    const base = t.fnDeclPtr(
        "id",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("T"), .span = .{} }},
        t.namedTy("T"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null),
        &[_][]const u8{},
    );
    base.generics = &[_]ast.GenericParam{.{ .name = "T" }};
    const unused_generic = t.fnDeclPtr(
        "unused",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("T"), .span = .{} }},
        t.namedTy("T"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null),
        &[_][]const u8{},
    );
    unused_generic.generics = &[_]ast.GenericParam{.{ .name = "T" }};

    // Two call sites, resolved through Program.call_mangled.
    const call_i32 = t.call(t.ident("id"), &[_]*ast.Expr{t.intLit("5")});
    const call_str = t.call(t.ident("id"), &[_]*ast.Expr{t.strLit("hi")});
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("a", null, call_i32, false),
        t.letStmt("s", null, call_str, false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("a"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.ident("s")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = base },
        .{ .fn_decl = unused_generic },
        .{ .fn_decl = main },
    });

    try prog.fn_sigs.put("id$i32", .{
        .name = "id$i32",
        .params = &[_]types.ParamInfo{.{ .name = "x", .ty = i32_id, .mutable = false }},
        .ret = i32_id,
        .decl = clone_i32,
    });
    try prog.fn_sigs.put("id$str", .{
        .name = "id$str",
        .params = &[_]types.ParamInfo{.{ .name = "x", .ty = str_id, .mutable = false }},
        .ret = str_id,
        .decl = clone_str,
    });
    try prog.call_mangled.put(call_i32, "id$i32");
    try prog.call_mangled.put(call_str, "id$str");
    try prog.instantiations.append(.{
        .base_name = "id",
        .kind = .func,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{"i32"},
        .mangled = "id$i32",
        .fn_decl = clone_i32,
    });
    try prog.instantiations.append(.{
        .base_name = "id",
        .kind = .func,
        .type_args = &[_]types.TypeId{str_id},
        .type_names = &[_][]const u8{"str"},
        .mangled = "id$str",
        .fn_decl = clone_str,
    });

    const c = try t.emitProgramWithProgram(f, &prog);

    // Exactly one C definition per mangled instantiation.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "int32_t z_g_id_i32(int32_t x) {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "zstr z_g_id_str(zstr x) {"));
    // Call sites point at the two distinct mangled functions.
    try testing.expect(std.mem.indexOf(u8, c, "z_g_id_i32(5)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_id_str(") != null);
    // Generic declarations are not emitted: no substituted placeholder type and
    // the non-instantiated generic fn has no symbol.
    try testing.expect(std.mem.indexOf(u8, c, "z_T") == null);
    try testing.expect(std.mem.indexOf(u8, c, "z_unused") == null);

    try t.compileRun(c, "5\nhi\n");
}


test "codegen: generic instantiation C name never aliases a user function (collision fix)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    var prog = types.Program.init(t.alloc, &ctx);

    // Generic base: fn max<T>(a: T, b: T) -> T { if (a > b) { return a; } return b; }
    const max_body = t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.gt, t.ident("a"), t.ident("b")),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.ident("a"))}, null),
            }},
            .else_block = t.block(&[_]*ast.Stmt{t.retStmt(t.ident("b"))}, null),
            .span = .{},
        }) })),
    }, null);
    const generic_max = t.fnDeclPtr(
        "max",
        &[_]ast.Param{
            .{ .name = "a", .ty = t.namedTy("T"), .span = .{} },
            .{ .name = "b", .ty = t.namedTy("T"), .span = .{} },
        },
        t.namedTy("T"),
        max_body,
        &[_][]const u8{},
    );
    generic_max.generics = &[_]ast.GenericParam{.{ .name = "T" }};

    // Cloned concrete instance max$i32 (same body, substituted types).
    const clone_max = t.fnDeclPtr(
        "max",
        &[_]ast.Param{
            .{ .name = "a", .ty = t.namedTy("i32"), .span = .{} },
            .{ .name = "b", .ty = t.namedTy("i32"), .span = .{} },
        },
        t.namedTy("i32"),
        max_body,
        &[_][]const u8{},
    );

    // User function whose C name (`z_max_i32`) used to collide with the instance.
    const user_max = t.fnDeclPtr(
        "max_i32",
        &[_]ast.Param{
            .{ .name = "a", .ty = t.namedTy("i32"), .span = .{} },
            .{ .name = "b", .ty = t.namedTy("i32"), .span = .{} },
        },
        t.namedTy("i32"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("a"))}, null),
        &[_][]const u8{},
    );

    const max_call = t.call(t.ident("max"), &[_]*ast.Expr{ t.intLit("3"), t.intLit("5") });
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("m", null, max_call, false),
        t.letStmt("u", null, t.call(t.ident("max_i32"), &[_]*ast.Expr{ t.intLit("1"), t.intLit("2") }), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("m"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("u"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = generic_max },
        .{ .fn_decl = user_max },
        .{ .fn_decl = main },
    });

    try prog.fn_sigs.put("max$i32", .{
        .name = "max$i32",
        .params = &[_]types.ParamInfo{
            .{ .name = "a", .ty = i32_id, .mutable = false },
            .{ .name = "b", .ty = i32_id, .mutable = false },
        },
        .ret = i32_id,
        .decl = clone_max,
    });
    try prog.call_mangled.put(max_call, "max$i32");
    try prog.instantiations.append(.{
        .base_name = "max",
        .kind = .func,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{"i32"},
        .mangled = "max$i32",
        .fn_decl = clone_max,
    });

    const c = try t.emitProgramWithProgram(f, &prog);
    // Instance and user function are distinct C symbols; neither is redefined.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "int32_t z_g_max_i32(int32_t a, int32_t b) {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "int32_t z_max_i32(int32_t a, int32_t b) {"));
    try testing.expect(std.mem.indexOf(u8, c, "z_g_max_i32(3, 5)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_max_i32(1, 2)") != null);
    try t.compileRun(c, "5\n1\n");
}

test "codegen: instance names stay unique even if sanitize() collides" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    var prog = types.Program.init(t.alloc, &ctx);

    const body = t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null);
    const clone = t.fnDeclPtr(
        "f",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("i32"), .span = .{} }},
        t.namedTy("i32"),
        body,
        &[_][]const u8{},
    );
    const generic_f = t.fnDeclPtr(
        "f",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("T"), .span = .{} }},
        t.namedTy("T"),
        body,
        &[_][]const u8{},
    );
    generic_f.generics = &[_]ast.GenericParam{.{ .name = "T" }};
    const main = t.fnDeclPtr(
        "main",
        &[_]ast.Param{},
        null,
        t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("ok")})),
        }, null),
        &[_][]const u8{},
    );
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = generic_f },
        .{ .fn_decl = main },
    });

    // Both mangled names sanitize to `f_a_b` => the second needs a suffix.
    for ([_][]const u8{ "f$a_b", "f$a$b" }) |mangled| {
        try prog.fn_sigs.put(mangled, .{
            .name = mangled,
            .params = &[_]types.ParamInfo{.{ .name = "x", .ty = i32_id, .mutable = false }},
            .ret = i32_id,
            .decl = clone,
        });
        try prog.instantiations.append(.{
            .base_name = "f",
            .kind = .func,
            .type_args = &[_]types.TypeId{i32_id},
            .type_names = &[_][]const u8{"i32"},
            .mangled = mangled,
            .fn_decl = clone,
        });
    }

    const c = try t.emitProgramWithProgram(f, &prog);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_f_a_b(") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_f_a_b_2(") != null);
    try t.compileRun(c, "ok\n");
}


test "codegen: generic aggregates (Box<T>, Pair<A,B>, nested) typedefs/methods/init (RFC-0005)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    // ---- types
    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const str_id = try ctx.add(.str);
    const void_id = try ctx.add(.void);
    const box_i32_id = try ctx.add(.{ .named = "Box$i32" });
    const box_str_id = try ctx.add(.{ .named = "Box$str" });
    const pair_id = try ctx.add(.{ .named = "Pair$i32$str" });
    const box_box_id = try ctx.add(.{ .named = "Box$Box$i32" });
    _ = pair_id;
    _ = box_box_id;
    const self_ptr_i32 = try ctx.add(.{ .ptr = .{ .child = box_i32_id, .mutable = false } });
    const self_mut_i32 = try ctx.add(.{ .ptr = .{ .child = box_i32_id, .mutable = true } });
    const self_ptr_str = try ctx.add(.{ .ptr = .{ .child = box_str_id, .mutable = false } });
    var prog = types.Program.init(t.alloc, &ctx);

    // ---- cloned method decls (bodies are concrete; sigs drive param types)
    const get_i32 = t.fnDeclPtr(
        "get",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Box"), false), .is_self = true, .span = .{} }},
        t.namedTy("T"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.field(t.selfRef(), "value"))}, null),
        &[_][]const u8{},
    );
    const set_i32 = t.fnDeclPtr(
        "set",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Box"), true), .is_self = true, .span = .{} },
            .{ .name = "v", .ty = t.namedTy("T"), .span = .{} },
        },
        null,
        t.block(&[_]*ast.Stmt{
            t.assignStmt(t.field(t.selfRef(), "value"), .assign, t.ident("v")),
        }, null),
        &[_][]const u8{},
    );
    const get_str = t.fnDeclPtr(
        "get",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Box"), false), .is_self = true, .span = .{} }},
        t.namedTy("T"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.field(t.selfRef(), "value"))}, null),
        &[_][]const u8{},
    );

    // ---- generic base declarations (never emitted as C)
    const box_decl = t.structDecl("Box", &[_]ast.FieldDecl{
        .{ .name = "value", .ty = t.namedTy("T"), .span = .{} },
    }, &[_]*ast.FnDecl{ get_i32, set_i32 });
    box_decl.generics = &[_]ast.GenericParam{.{ .name = "T" }};
    const pair_decl = t.structDecl("Pair", &[_]ast.FieldDecl{
        .{ .name = "first", .ty = t.namedTy("A"), .span = .{} },
        .{ .name = "second", .ty = t.namedTy("B"), .span = .{} },
    }, &[_]*ast.FnDecl{});
    pair_decl.generics = &[_]ast.GenericParam{.{ .name = "A" }, .{ .name = "B" }};

    // ---- Program aggregates for each instance (checker's metadata)
    try prog.aggregates.put("Box$i32", try t.aggInfo("Box$i32", &[_]types.FieldInfo{
        .{ .name = "value", .ty = i32_id, .public = true },
    }, &[_]TestMethod{
        .{ .name = "get", .decl = get_i32 },
        .{ .name = "set", .decl = set_i32 },
    }));
    try prog.aggregates.put("Box$str", try t.aggInfo("Box$str", &[_]types.FieldInfo{
        .{ .name = "value", .ty = str_id, .public = true },
    }, &[_]TestMethod{
        .{ .name = "get", .decl = get_str },
    }));
    try prog.aggregates.put("Pair$i32$str", try t.aggInfo("Pair$i32$str", &[_]types.FieldInfo{
        .{ .name = "first", .ty = i32_id, .public = true },
        .{ .name = "second", .ty = str_id, .public = true },
    }, &[_]TestMethod{}));
    try prog.aggregates.put("Box$Box$i32", try t.aggInfo("Box$Box$i32", &[_]types.FieldInfo{
        .{ .name = "value", .ty = box_i32_id, .public = true },
    }, &[_]TestMethod{}));

    // ---- fn_sigs for instance methods (keys "Box$i32.get", ...)
    try prog.fn_sigs.put("Box$i32.get", .{
        .name = "Box$i32.get",
        .params = &[_]types.ParamInfo{.{ .name = "self", .ty = self_ptr_i32, .mutable = false }},
        .ret = i32_id,
        .decl = get_i32,
    });
    try prog.fn_sigs.put("Box$i32.set", .{
        .name = "Box$i32.set",
        .params = &[_]types.ParamInfo{
            .{ .name = "self", .ty = self_mut_i32, .mutable = true },
            .{ .name = "v", .ty = i32_id, .mutable = false },
        },
        .ret = void_id,
        .decl = set_i32,
    });
    try prog.fn_sigs.put("Box$str.get", .{
        .name = "Box$str.get",
        .params = &[_]types.ParamInfo{.{ .name = "self", .ty = self_ptr_str, .mutable = false }},
        .ret = str_id,
        .decl = get_str,
    });

    // ---- instantiations (order defines emission/dedupe)
    try prog.instantiations.append(.{
        .base_name = "Box", .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id}, .type_names = &[_][]const u8{"i32"},
        .mangled = "Box$i32", .struct_decl = box_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Box", .kind = .aggregate,
        .type_args = &[_]types.TypeId{str_id}, .type_names = &[_][]const u8{"str"},
        .mangled = "Box$str", .struct_decl = box_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Pair", .kind = .aggregate,
        .type_args = &[_]types.TypeId{ i32_id, str_id }, .type_names = &[_][]const u8{ "i32", "str" },
        .mangled = "Pair$i32$str", .struct_decl = pair_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Box", .kind = .aggregate,
        .type_args = &[_]types.TypeId{box_i32_id}, .type_names = &[_][]const u8{"Box$i32"},
        .mangled = "Box$Box$i32", .struct_decl = box_decl,
    });

    // ---- main: struct init / field access / instance method calls
    const b_ty = t.namedTyArgs("Box", &[_]*ast.TypeRef{t.namedTy("i32")});
    const s_ty = t.namedTyArgs("Box", &[_]*ast.TypeRef{t.namedTy("str")});
    const bb_ty = t.namedTyArgs("Box", &[_]*ast.TypeRef{t.namedTyArgs("Box", &[_]*ast.TypeRef{t.namedTy("i32")})});
    const p_ty = t.namedTyArgs("Pair", &[_]*ast.TypeRef{ t.namedTy("i32"), t.namedTy("str") });
    const b_ident = t.ident("b");
    const s_ident = t.ident("s");
    const bb_ident = t.ident("bb");
    const p_ident = t.ident("p");
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("b", b_ty, t.structInit("Box", &[_]ast.FieldInit{
            .{ .name = "value", .value = t.intLit("7"), .span = .{} },
        }), true),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.field(b_ident, "get"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.call(t.field(b_ident, "set"), &[_]*ast.Expr{t.intLit("9")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.field(b_ident, "get"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.letStmt("s", s_ty, t.structInit("Box", &[_]ast.FieldInit{
            .{ .name = "value", .value = t.strLit("hi"), .span = .{} },
        }), true),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.call(t.field(s_ident, "get"), &[_]*ast.Expr{})})),
        t.letStmt("bb", bb_ty, t.structInit("Box", &[_]ast.FieldInit{
            .{ .name = "value", .value = t.structInit("Box", &[_]ast.FieldInit{
                .{ .name = "value", .value = t.intLit("5"), .span = .{} },
            }), .span = .{} },
        }), true),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.field(t.field(bb_ident, "value"), "get"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.letStmt("p", p_ty, t.structInit("Pair", &[_]ast.FieldInit{
            .{ .name = "first", .value = t.intLit("1"), .span = .{} },
            .{ .name = "second", .value = t.strLit("x"), .span = .{} },
        }), true),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.field(p_ident, "first"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.field(p_ident, "second")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .struct_decl = box_decl },
        .{ .struct_decl = pair_decl },
        .{ .fn_decl = main },
    });

    const c = try t.emitProgramWithProgram(f, &prog);

    // One typedef per instance; generic base declarations emit nothing.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "struct z_g_Box_i32 {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "struct z_g_Box_str {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "struct z_g_Pair_i32_str {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "struct z_g_Box_Box_i32 {"));
    try testing.expect(std.mem.indexOf(u8, c, "struct z_Box {") == null);
    try testing.expect(std.mem.indexOf(u8, c, "struct z_Pair {") == null);
    // Nested instance field uses the nested instance C type.
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Box_i32 value;") != null);
    // Methods: exactly one prototype + one definition each.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "z_g_Box_i32_get(z_g_Box_i32* self);"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "z_g_Box_i32_get(z_g_Box_i32* self) {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "z_g_Box_i32_set(z_g_Box_i32* self, int32_t v);"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "z_g_Box_i32_set(z_g_Box_i32* self, int32_t v) {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "z_g_Box_str_get(z_g_Box_str* self);"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "z_g_Box_str_get(z_g_Box_str* self) {"));
    // Instance struct literals and method calls are wired.
    try testing.expect(std.mem.indexOf(u8, c, "(z_g_Box_i32){.value = 7}") != null);
    try testing.expect(std.mem.indexOf(u8, c, "(z_g_Box_Box_i32){.value = (z_g_Box_i32){.value = 5}}") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Box_i32_get(&(b))") != null);

    try t.compileRun(c, "7\n9\nhi\n5\n1\nx\n");
}

test "codegen: generic enum instance (Maybe<T>) typedef + payload + match (RFC-0005)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const maybe_id = try ctx.add(.{ .named = "Maybe$i32" });
    _ = maybe_id;
    var prog = types.Program.init(t.alloc, &ctx);

    const base_enum = t.enumDecl("Maybe", &[_]ast.EnumVariant{
        .{ .name = "none", .payload = null, .span = .{} },
        .{ .name = "some", .payload = t.namedTy("T"), .span = .{} },
    });
    base_enum.generics = &[_]ast.GenericParam{.{ .name = "T" }};

    const inst = try t.alloc.create(types.EnumInfo);
    inst.* = .{
        .name = "Maybe$i32",
        .variants = &[_]types.VariantInfo{
            .{ .name = "none", .payload = null, .tag = 0 },
            .{ .name = "some", .payload = i32_id, .tag = 1 },
        },
    };
    try prog.enums.put("Maybe$i32", inst);
    try prog.instantiations.append(.{
        .base_name = "Maybe", .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id}, .type_names = &[_][]const u8{"i32"},
        .mangled = "Maybe$i32", .struct_decl = null,
    });

    const m_ty = t.namedTyArgs("Maybe", &[_]*ast.TypeRef{t.namedTy("i32")});
    const m_ident = t.ident("m");
    const arm_none = ast.MatchExpr.Arm{
        .pattern = .{ .variant = .{ .name = "none", .binding = null, .span = .{} } },
        .body = t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("none")})),
        }, null),
    };
    const arm_some = ast.MatchExpr.Arm{
        .pattern = .{ .variant = .{ .name = "some", .binding = "v", .span = .{} } },
        .body = t.block(&[_]*ast.Stmt{
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("v"), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        }, null),
    };
    const match_e = t.e(.{ .match_expr = @constCast(&ast.MatchExpr{
        .subject = m_ident,
        .arms = &[_]ast.MatchExpr.Arm{ arm_none, arm_some },
        .span = .{},
    }) });
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("m", m_ty, t.enumLit("some", t.intLit("3")), false),
        t.exprStmt(match_e),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .enum_decl = base_enum },
        .{ .fn_decl = main },
    });

    const c = try t.emitProgramWithProgram(f, &prog);
    // Instance enum typedef + tag constants, generic base emits nothing.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "} z_g_Maybe_i32_tag;"));
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Maybe_i32_some") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_Maybe_tag") == null);
    try testing.expect(std.mem.indexOf(u8, c, ".tag = z_g_Maybe_i32_some, .u = { .some = 3 }") != null);
    try testing.expect(std.mem.indexOf(u8, c, "== z_g_Maybe_i32_some") != null);
    try t.compileRun(c, "3\n");
}
