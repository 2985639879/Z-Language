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

/// §8.4.5: per-pass accounting reported by `z build --stats`.
pub const CheckStats = struct {
    /// Runtime check call sites remaining in the generated C (bounds +
    /// overflow-checked arithmetic helpers).
    emitted: u64 = 0,
    /// Checks removed by the elimination pass (sum of the categories below).
    eliminated: u64 = 0,
    /// for-in induction loops: per-iteration index checks not emitted.
    iter: u64 = 0,
    /// Compile-time constant indices / folded arithmetic checks.
    const_: u64 = 0,
    /// Range check merged into one validated slice range.
    merge: u64 = 0,
    /// Duplicate check on the same (base, index) in one basic block.
    dup: u64 = 0,
    /// §7.4.2.4 module reachability pruning (M3-9).
    reach_kept: u64 = 0,
    reach_pruned: u64 = 0,
    reach_conservative: bool = false,
};

pub const Options = struct {
    /// Checked program, when available. Used as a type oracle only.
    program: ?*const types.Program = null,
    /// main module first, imported modules after.
    modules: []const ModuleInput,
    /// Emit a C `main` that runs every `#[test]` function instead of the
    /// program entry point.
    test_mode: bool = false,
    /// RFC-0013: substring filter on test/bench function names (source name).
    test_filter: ?[]const u8 = null,
    /// RFC-0013: `z test --bench` mode (run `#[bench]` functions instead of tests).
    test_bench: bool = false,
    test_seed: u64 = 0,
    test_fuzz: bool = false,
    test_diff: bool = false,
    test_fuzz_iters: u32 = 256,
    /// M3-4 §19.1/§19.2: per-function coverage counters + dump at exit.
    coverage: bool = false,
    /// RFC-0013: measured iterations for `#[bench]` (warmup is always 100).
    test_iters: u32 = 1000,
    /// Where codegen-level diagnostics (unsupported constructs) are reported.
    diags: ?*diag.DiagBag = null,
    /// Optional §8.4 elimination-pass counters (`--stats`).
    stats: ?*CheckStats = null,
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
    /// Function pointer type: `fn (A, B) -> C` (RFC-0011 / M1 subset §4.5).
    /// `ret` is a pointer to keep the union's size finite (recursive types).
    func: FuncTy,
    named: []const u8,
    /// A bare `uint32_t` error code (`error.NAME`, catch binding).
    error_code,
    null_ty,
    unknown,

    const IntTy = struct { bits: u16, signed: bool, alias: ?[]const u8 = null };
    const ArrayTy = struct { len: u64, elem: *Ty };
    const PtrTy = struct { child: *Ty, mutable: bool };
    const FuncTy = struct { params: []const Ty, ret: *Ty };
};

fn isFuncTy(t: Ty) bool {
    return t == .func;
}

fn tyEql(a: Ty, b: Ty) bool {
    if (@as(std.meta.Tag(Ty), a) != @as(std.meta.Tag(Ty), b)) return false;
    return switch (a) {
        .void, .bool_, .char_, .str, .error_code, .null_ty, .unknown => true,
        .int => |x| x.bits == b.int.bits and x.signed == b.int.signed,
        .float => |x| x == b.float,
        .slice, .many_ptr, .optional, .error_union => |x| tyEql(x.*, switch (b) {
            .slice => |y| y.*,
            .many_ptr => |y| y.*,
            .optional => |y| y.*,
            .error_union => |y| y.*,
            else => unreachable,
        }),
        .array => |x| x.len == b.array.len and tyEql(x.elem.*, b.array.elem.*),
        .ptr, .raw_ptr => |x| x.mutable == (switch (b) {
            .ptr => |y| y.mutable,
            .raw_ptr => |y| y.mutable,
            else => unreachable,
        }) and tyEql(x.child.*, switch (b) {
            .ptr => |y| y.child.*,
            .raw_ptr => |y| y.child.*,
            else => unreachable,
        }),
        .func => |x| blk: {
            if (x.params.len != b.func.params.len) break :blk false;
            for (x.params, b.func.params) |pa, pb| if (!tyEql(pa, pb)) break :blk false;
            break :blk tyEql(x.ret.*, b.func.ret.*);
        },
        .named => |x| std.mem.eql(u8, x, b.named),
    };
}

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

/// Unannotated integer inference ladder (mirrors `checker.inferIntBinding`):
/// the smallest integer type that holds `v` — `int32_t`, else `int64_t`, else
/// `uint64_t`; `null` when nothing fits (the checker reports E0202 first).
fn intInferTy(v: i128) ?Ty {
    if (v >= std.math.minInt(i32) and v <= std.math.maxInt(i32)) return i32Ty();
    if (v >= std.math.minInt(i64) and v <= std.math.maxInt(i64)) return Ty{ .int = .{ .bits = 64, .signed = true } };
    if (v >= 0 and v <= std.math.maxInt(u64)) return Ty{ .int = .{ .bits = 64, .signed = false } };
    return null;
}

// ---------------------------------------------------------------------------
// Semantic table entries
// ---------------------------------------------------------------------------

const Buf = std.ArrayList(u8);

const CovLine = struct {
    path: []const u8,
    line: u32,
};

const CovBranch = struct {
    path: []const u8,
    line: u32,
};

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
    /// When this local is bound to the length of a collection (`let n =
    /// @len(xs)` / `xs.len`), the collection's C text. Enables while-loop
    /// induction elimination for `while (i < n) { xs[i] }` (§8.4.3.4).
    len_base: ?[]const u8 = null,
    /// Known length when `len_base` names a statically sized collection.
    len_count: ?u64 = null,
    /// Conservative value range (§8.4.3.2). For aggregate locals this is the
    /// range of the innermost scalar elements (for bounds-free indexing).
    rmin: ?i128 = null,
    rmax: ?i128 = null,
    /// For aggregate locals built from struct literals: field name -> range.
    field_ranges: ?*RangeMap = null,
    /// Ranges were refined to a fixed point covering every loop iteration, so
    /// they stay valid even though assignments inside the loop mutate the value.
    invariant_ranges: bool = false,
    /// M3-2: C declaration is a raw fixed array `T name[N]` (not `zaN_T`).
    raw_array: bool = false,
    /// RFC-0003 M3-11: catch binding's 16-byte error payload slot text.
    err_payload: ?[]const u8 = null,
    /// Loop-nesting depth at declaration time. Accumulator growth is bounded by
    /// only the loops entered *after* the declaration (the value is
    /// re-initialized each time the declaring enclosing loop iterates).
    decl_loop_depth: u32 = 0,
    /// RAII: an owning local/parameter clears this flag when moved or manually
    /// deinitialized. Its scope-exit cleanup calls deinit only while still set.
    owner_flag: ?[]const u8 = null,
    deinit_fn: ?*FnInfo = null,
};

/// §8.4.3.4: a proven while-loop induction variable.
/// While the body runs, `var` is known to satisfy `0 <= var < bound`, so
/// accesses `base[var]` on a matching base need no bounds check.
const LoopIndexCtx = struct {
    var_name: []const u8,
    var_cname: []const u8,
    /// Collection C text when the bound is `@len(base)` / `base.len`.
    base_text: ?[]const u8 = null,
    /// Proven inclusive range of the induction variable inside cond/body.
    lower: i128 = 0,
    upper: ?i128 = null,
    /// Provable iteration count (upper - lower + 1 when both knowable, or the
    /// statically known collection length for `@len(base)` bounds).
    bound_count: ?u64 = null,
};

/// §8.4.3.1 guard-aware BCE: path-sensitive facts valid only inside a branch
/// (`if (i < @len(xs))` then-block / loop body when the condition holds).
const GuardFact = struct {
    kind: enum { below_len, below_const, lower },
    idx_name: []const u8,
    base_text: []const u8 = "",
    known_len: ?usize = null,
    /// For `below_const`: `idx < bound`.
    bound: i128 = 0,
    lower: i128 = 0,
    valid: bool = true,
};

/// LICM-lite: hoisted loop-invariant lengths (`@len(base)` / `base.len`).
const LenHoist = struct { base_text: []const u8, temp: []const u8 };

const DeferEntry = struct {
    scope: u32,
    code: []const u8 = "",
    /// RFC-0009: a scope is modelled as a cleanup entry so every exit path
    /// (return / error propagation / break / continue / fallthrough) unwinds it.
    kind: enum { code, temporary, scope } = .code,
    scope_var: []const u8 = "",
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
    /// Compile-time integer value (literals + folded arithmetic). Used for
    /// constant-index elimination (§8.4.3.1) and overflow-check elimination
    /// (§8.4.3.2).
    known: ?i128 = null,
    /// Compile-time length for values whose length is statically known
    /// (string literals, array values, already-checked slice ranges).
    known_len: ?usize = null,
    /// Conservative compile-time value range (for overflow-check elimination
    /// and identity simplifications, §8.4.3.2).
    rmin: ?i128 = null,
    rmax: ?i128 = null,
    /// For aggregate values built from constants: field name -> range.
    field_ranges: ?*RangeMap = null,
    /// `text` is a simple C lvalue (local/const/self) safe to evaluate
    /// repeatedly without a temporary copy.
    stable: bool = false,
    /// M3-2: value text denotes a raw C array lvalue (`T name[N]`).
    raw_array: bool = false,
    /// RFC-0003 M3-11: error value payload C expression + its type.
    err_payload: ?[]const u8 = null,
    err_payload_ty: ?Ty = null,
    /// The value range stays valid across loop iterations (derived only from
    /// literals, immutable locals/consts, or the current induction range).
    /// Mutable aggregates invalidate it; this keeps §8.4.3.2 proofs sound.
    range_stable: bool = false,
    /// RAII ownership flag when this value came directly from an owning local.
    owner_flag: ?[]const u8 = null,
};

const CURRENT_MODULE_SEP = "\x00";

/// §8.4.3.2: conservative compile-time value range [lo, hi].
const Range = [2]i128;
const RangeMap = std.StringHashMap(Range);

// -- RFC-0006: dyn / vtable codegen ----------------------------------------

const SlotInfo = struct {
    name: []const u8,
    ret_c: []const u8,
    params_c: []const []const u8,
};

const ThunkInfo = struct {
    name: []const u8,
    method: []const u8,
    callee: []const u8,
    ret_c: []const u8,
    params_c: []const []const u8,
};

const DynVt = struct {
    iface: []const u8,
    target: []const u8,
    target_c: []const u8,
    vt_c: []const u8,
    vt_type_c: []const u8,
    dyn_c: []const u8,
    thunks: []const ThunkInfo,
};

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
    /// RAII: aggregate C name -> synthesized recursive destructor C name.
    /// The entry is installed before emitting the body so nested aggregates can
    /// safely refer back to an already-started destructor.
    destroy_names: std.StringHashMap([]const u8),
    /// RFC-0005: generic aggregate/enum instances, keyed by checker-mangled name
    /// (e.g. "Box$i32"). Kept apart from user declarations so generic bases are
    /// never emitted unless instantiated.
    inst_aggs: std.StringHashMap(*AggInfo),
    inst_agg_order: std.ArrayList(*AggInfo),
    inst_enums: std.StringHashMap(*EnumInfoC),
    inst_enum_order: std.ArrayList(*EnumInfoC),
    inst_agg_done: std.StringHashMap(void),
    inst_enum_done: std.StringHashMap(void),
    /// §8.4 elimination pass accounting (null unless `--stats`).
    stats: ?*CheckStats = null,
    /// M3-4: coverage-instrumented functions (sorted by C name) and index map.
    cov_fns: std.ArrayList(*FnInfo),
    cov_index: std.StringHashMap(u32),
    cov_lines: std.ArrayList(CovLine),
    cov_line_index: std.StringHashMap(u32),
    cov_brs: std.ArrayList(CovBranch),
    cov_br_index: std.StringHashMap(u32),
    cov_emitted: bool = false,
    /// §7.4.2.4: module reachability from main/test/bench/fuzz roots.
    reachable_modules: []bool = &.{},
    /// M3-22: names of raw C arrays emitted for comptime-array globals.
    raw_const: std.StringHashMap(void),
    /// §8.4.3.3: duplicate-check dedupe cache, cleared per statement/basic
    /// block. Key: "<base-text>|<index-text>" -> C temp holding the checked index.
    check_cache: std.StringHashMap([]const u8),
    /// §8.4.3.4: active while-loop induction scopes (innermost last).
    loop_indices: std.ArrayList(LoopIndexCtx),
    /// Lexical loop nesting, independent of whether a range proof succeeded.
    loop_depth: u32 = 0,
    /// Ranges of locals declared inside a loop body, visible only while running
    /// the loop-invariant fixed point (before body emission).
    virtual_ranges: std.StringHashMap(Range),
    /// RFC-0006: dyn interface C typedefs already emitted.
    dyn_done: std.StringHashMap(void),
    /// Interface name -> vtable slot layout (declaration order).
    dyn_slots: std.StringHashMap([]SlotInfo),
    /// "Iface\x00Target" -> vtable instance C name.
    dyn_vt_names: std.StringHashMap([]const u8),
    /// Emitted vtable instances + their thunks, in deterministic order.
    dyn_vts: std.ArrayList(*DynVt),
    /// Vtable objects actually referenced by a coercion (§7.4: unused impls of a
    /// dyn interface produce no vtable code, avoiding -Wunused-const-variable).
    dyn_vt_used: std.StringHashMap(void),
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
    /// RFC-0009: active `scope { }` C handles (innermost last) for `spawn`.
    scope_vars: std.ArrayList([]const u8),
    /// M3-2: temporary flag so the outermost array literal of a raw local array
    /// emits `{...}` (C array initializer) instead of `(zaN_T){ .d = {...} }`.
    raw_array_init: bool = false,
    /// RFC-0015: while collecting *generic base declarations* (never emitted),
    /// unresolved `[N]T` refs are placeholder-typed instead of E0901; concrete
    /// instances always carry resolved `array` refs and use strict typing.
    lenient_decl_types: bool = false,
    /// §8.4.3.1 guard-aware bounds facts (path-sensitive; see GuardFact).
    guard_facts: std.ArrayList(GuardFact),
    /// §8.4.3.4 LICM-lite: hoisted invariant collection lengths.
    len_hoists: std.ArrayList(LenHoist),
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
            .destroy_names = std.StringHashMap([]const u8).init(alloc),
            .inst_aggs = std.StringHashMap(*AggInfo).init(alloc),
            .inst_agg_order = std.ArrayList(*AggInfo).init(alloc),
            .inst_enums = std.StringHashMap(*EnumInfoC).init(alloc),
            .inst_enum_order = std.ArrayList(*EnumInfoC).init(alloc),
            .inst_agg_done = std.StringHashMap(void).init(alloc),
            .inst_enum_done = std.StringHashMap(void).init(alloc),
            .stats = opts.stats,
            .cov_fns = std.ArrayList(*FnInfo).init(alloc),
            .cov_index = std.StringHashMap(u32).init(alloc),
            .cov_lines = std.ArrayList(CovLine).init(alloc),
            .cov_line_index = std.StringHashMap(u32).init(alloc),
            .cov_brs = std.ArrayList(CovBranch).init(alloc),
            .cov_br_index = std.StringHashMap(u32).init(alloc),
            .reachable_modules = &.{},
            .raw_const = std.StringHashMap(void).init(alloc),
            .virtual_ranges = std.StringHashMap(Range).init(alloc),
            .dyn_done = std.StringHashMap(void).init(alloc),
            .dyn_slots = std.StringHashMap([]SlotInfo).init(alloc),
            .dyn_vt_names = std.StringHashMap([]const u8).init(alloc),
            .dyn_vts = std.ArrayList(*DynVt).init(alloc),
            .dyn_vt_used = std.StringHashMap(void).init(alloc),
            .check_cache = std.StringHashMap([]const u8).init(alloc),
            .loop_indices = std.ArrayList(LoopIndexCtx).init(alloc),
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
            .scope_vars = std.ArrayList([]const u8).init(alloc),
            .guard_facts = std.ArrayList(GuardFact).init(alloc),
            .len_hoists = std.ArrayList(LenHoist).init(alloc),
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

    // -- §8.4.5 elimination-pass accounting --------------------------------

    fn countCheck(self: *Self) void {
        if (self.stats) |st| st.emitted += 1;
    }

    fn countElimIter(self: *Self) void {
        if (self.stats) |st| {
            st.eliminated += 1;
            st.iter += 1;
        }
    }

    fn countElimConst(self: *Self) void {
        if (self.stats) |st| {
            st.eliminated += 1;
            st.const_ += 1;
        }
    }

    fn countElimMerge(self: *Self) void {
        if (self.stats) |st| {
            st.eliminated += 1;
            st.merge += 1;
        }
    }

    fn countElimDup(self: *Self) void {
        if (self.stats) |st| {
            st.eliminated += 1;
            st.dup += 1;
        }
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
            .func => |f| try self.fmt("fn_{s}", .{try self.mangle(f.ret.*)}),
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
                if (isVoid(e.*)) break :blk self.ensureErrUnionVoid();
                break :blk self.ensureErrUnion(e);
            },
            .ptr => |p| self.fmt("{s}*", .{try self.cType(p.child.*)}),
            .raw_ptr => |p| self.fmt("{s}*", .{try self.cType(p.child.*)}),
            .func => |f| self.fmt("{s} (*)({s})", .{ try self.cType(f.ret.*), try self.cParamTypes(f.params) }),
            .named => |n| self.ensureNamed(n),
            .error_code => "uint32_t",
            .null_ty => "void*",
            .unknown => "int32_t",
        };
    }

    fn cParamTypes(self: *Self, params: []const Ty) anyerror![]const u8 {
        if (params.len == 0) return "void";
        var out = Buf.init(self.alloc);
        for (params, 0..) |p, i| {
            if (i != 0) try out.appendSlice(", ");
            try out.appendSlice(try self.cType(p));
        }
        return out.items;
    }

    /// C declaration with the name placed correctly (`Ret (*name)(args)` for
    /// function-pointer types, `Type name` otherwise).
    fn cDeclarator(self: *Self, ty: Ty, name: []const u8) anyerror![]const u8 {
        return switch (ty) {
            .func => |f| self.fmt("{s} (*{s})({s})", .{ try self.cType(f.ret.*), name, try self.cParamTypes(f.params) }),
            else => self.fmt("{s} {s}", .{ try self.cType(ty), name }),
        };
    }

    /// Full C function signature: `Ret name(params)`.
    ///
    /// A function type's C spelling (`cType`) is an *abstract* declarator —
    /// `int32_t (*)(int32_t)` — which has no identifier slot. Emitting it in
    /// return position yields `int32_t (*)(int32_t) z_pick(bool)` and the C
    /// compiler rejects it ("expected identifier or '('"). The named
    /// declarator must therefore wrap the whole signature:
    /// `int32_t (*z_pick(bool))(int32_t)`.
    fn cFnSignature(self: *Self, ret: Ty, c_name: []const u8, params: []const u8) anyerror![]const u8 {
        return switch (ret) {
            .func => |f| self.fmt("{s} (*{s}({s}))({s})", .{
                try self.cType(f.ret.*),
                c_name,
                params,
                try self.cParamTypes(f.params),
            }),
            else => self.fmt("{s} {s}({s})", .{ try self.cType(ret), c_name, params }),
        };
    }

    fn addUnit(self: *Self, name: []const u8, code: []const u8) !void {
        try self.units.append(code);
        try self.unit_names.put(try self.alloc.dupe(u8, name), {});
    }

    fn ensureSlice(self: *Self, elem: *Ty) ![]const u8 {
        const name = try self.fmt("zs_{s}", .{try self.mangle(elem.*)});
        if (self.unit_names.contains(name)) return name;
        const member = switch (elem.*) {
            .func => |f| try self.fmt("{s} (*ptr)({s})", .{ try self.cType(f.ret.*), try self.cParamTypes(f.params) }),
            else => try self.fmt("{s}* ptr", .{try self.cType(elem.*)}),
        };
        const code = try self.fmt("typedef struct {{ {s}; size_t len; }} {s};", .{ member, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureArray(self: *Self, len: u64, elem: *Ty) ![]const u8 {
        const name = try self.fmt("za{d}_{s}", .{ len, try self.mangle(elem.*) });
        if (self.unit_names.contains(name)) return name;
        // RFC-0011: arrays of function pointers need declarator syntax.
        const member = switch (elem.*) {
            .func => |f| try self.fmt("{s} (*d[{d}])({s})", .{ try self.cType(f.ret.*), len, try self.cParamTypes(f.params) }),
            else => try self.fmt("{s} d[{d}]", .{ try self.cType(elem.*), len }),
        };
        const code = try self.fmt("typedef struct {{ {s}; }} {s};", .{ member, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureOptional(self: *Self, inner: *Ty) ![]const u8 {
        const name = try self.fmt("zo_{s}", .{try self.mangle(inner.*)});
        if (self.unit_names.contains(name)) return name;
        // A function-typed payload needs declarator syntax (`T (*val)(...)`),
        // not the abstract declarator `cType` returns.
        const member = try self.cDeclarator(inner.*, "val");
        const code = try self.fmt("typedef struct {{ bool has; {s}; }} {s};", .{ member, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureErrUnionVoid(self: *Self) ![]const u8 {
        const name = "ze_void";
        if (self.unit_names.contains(name)) return name;
        const code = "typedef struct { uint32_t err; _Alignas(8) uint8_t z_payload[16]; } ze_void;";
        try self.addUnit(name, code);
        return name;
    }

    fn ensureErrUnion(self: *Self, inner: *Ty) ![]const u8 {
        const name = try self.fmt("ze_{s}", .{try self.mangle(inner.*)});
        if (self.unit_names.contains(name)) return name;
        // A function-typed payload needs declarator syntax (`T (*val)(...)`),
        // not the abstract declarator `cType` returns.
        const member = try self.cDeclarator(inner.*, "val");
        const code = try self.fmt("typedef struct {{ uint32_t err; _Alignas(8) uint8_t z_payload[16]; {s}; }} {s};", .{ member, name });
        try self.addUnit(name, code);
        return name;
    }

    fn ensureNamed(self: *Self, raw_name: []const u8) ![]const u8 {
        if (dynIfaceOfName(raw_name)) |iface| return self.ensureDyn(iface);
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
                try code.writer().print("  {s};\n", .{try self.cDeclarator(fld.ty, try self.cIdent(fld.name))});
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
            // RFC-0015: `Buf<i32, 4>` — value args become `$4` in the instance
            // key so distinct Ns have distinct C typedefs/functions.
            .int_lit => |v| self.fmt("{d}", .{v}),
            // Checker must resolve `[N]T` to `array` before codegen (generic
            // declaration refs only reach here if that resolution was skipped).
            .array_param => |a| self.cgErr("E0901", .{}, "codegen: unresolved comptime array parameter '[{s}]T' (checker must instantiate value params before codegen)", .{a.name}),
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
            .named => |n| blk: {
                // RFC-0019: the parser keeps `dyn Container<i32>` as
                // `named{name="dyn Container", args=[i32]}`; codegen must
                // canonicalize it to the checker's instance name
                // `dyn Container$i32` before resolving Program.interfaces.
                if (dynIfaceOfName(n.name)) |iface_base| {
                    if (n.args.len == 0) break :blk Ty{ .named = try self.alloc.dupe(u8, n.name) };
                    var iface: []const u8 = try self.alloc.dupe(u8, iface_base);
                    for (n.args) |a| iface = try self.fmt("{s}${s}", .{ iface, try self.mangleRef(a) });
                    break :blk Ty{ .named = try self.fmt("dyn {s}", .{iface}) };
                }
                break :blk self.tyFromNamed(n.name, n.args);
            },
            .slice => |e| Ty{ .slice = try self.mk(try self.tyFromRef(e)) },
            .many_ptr => |e| Ty{ .many_ptr = try self.mk(try self.tyFromRef(e)) },
            .array => |a| Ty{ .array = .{ .len = a.len, .elem = try self.mk(try self.tyFromRef(a.elem)) } },
            .inferred_array => |e| Ty{ .slice = try self.mk(try self.tyFromRef(e)) },
            .optional => |e| Ty{ .optional = try self.mk(try self.tyFromRef(e)) },
            .error_union => |e| Ty{ .error_union = try self.mk(try self.tyFromRef(e)) },
            // RFC-0002 §C: `Set!T` and `!T` share the same C ABI (zerr_T / uint32_t).
            .error_set_union => |e| Ty{ .error_union = try self.mk(try self.tyFromRef(e.payload)) },
            // RFC-0015: value/array params are resolved by the checker into
            // concrete `array` refs for each instantiation; if they leak here
            // the program is malformed for codegen.
            .int_lit => |v| blk: {
                if (self.lenient_decl_types) break :blk Ty{ .named = try self.fmt("__comptime_value_{d}", .{v}) };
                break :blk self.cgErr("E0901", .{}, "codegen: comptime integer value '{d}' used as a type (checker must substitute it into the instance)", .{v});
            },
            .array_param => |a| blk: {
                if (self.lenient_decl_types) break :blk Ty{ .named = try self.fmt("__array_param_{s}", .{a.name}) };
                break :blk self.cgErr("E0901", .{}, "codegen: unresolved comptime array parameter '[{s}]T' as a type (checker must instantiate value params)", .{a.name});
            },
            .ptr => |p| Ty{ .ptr = .{ .child = try self.mk(try self.tyFromRef(p.child)), .mutable = p.mutable } },
            .raw_ptr => |p| Ty{ .raw_ptr = .{ .child = try self.mk(try self.tyFromRef(p.child)), .mutable = p.mutable } },
            .func => |f| blk: {
                var params = std.ArrayList(Ty).init(self.alloc);
                for (f.params) |p| try params.append(try self.tyFromRef(p));
                const ret: Ty = if (f.ret) |ret_ref| try self.tyFromRef(ret_ref) else Ty.void;
                break :blk Ty{ .func = .{ .params = params.items, .ret = try self.mk(ret) } };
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
            .func => |f| blk: {
                var params = std.ArrayList(Ty).init(self.alloc);
                for (f.params) |pid| try params.append(try self.tyFromTypeId(pid));
                const ret = try self.tyFromTypeId(f.ret);
                break :blk Ty{ .func = .{ .params = params.items, .ret = try self.mk(ret) } };
            },
            .comptime_int => i32Ty(),
            .comptime_float => Ty{ .float = 64 },
            .null_type => Ty.null_ty,
        };
    }

    /// True when the checker recorded `comptime_int` for this expression (an
    /// all-literal expression it did not unify to a concrete integer type).
    fn programTyIsComptimeInt(self: *Self, e: *const ast.Expr) bool {
        const p = self.program orelse return false;
        const id = p.typeOf(e);
        if (id == types.unknown_type) return false;
        return switch (p.types.get(id)) {
            .comptime_int => true,
            else => false,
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
                    const saved = self.lenient_decl_types;
                    self.lenient_decl_types = fd.generics.len != 0;
                    defer self.lenient_decl_types = saved;
                    const info = try self.makeFn(m, fd, false, null);
                    try self.addTopFn(info);
                },
                .struct_decl => |sd| {
                    const saved = self.lenient_decl_types;
                    self.lenient_decl_types = sd.generics.len != 0;
                    const agg = try self.makeAgg(m, sd);
                    self.lenient_decl_types = saved;
                    for (sd.methods) |md| {
                        const saved2 = self.lenient_decl_types;
                        self.lenient_decl_types = sd.generics.len != 0 or md.generics.len != 0;
                        const info = try self.makeFn(m, md, true, agg.name);
                        self.lenient_decl_types = saved2;
                        try agg.methods.put(try self.alloc.dupe(u8, md.name), info);
                    }
                },
                .enum_decl => |ed| {
                    const saved = self.lenient_decl_types;
                    self.lenient_decl_types = ed.generics.len != 0;
                    defer self.lenient_decl_types = saved;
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

    /// M3: an unannotated module-level `const` has no syntactic type, so the
    /// backend used to leave `ConstInfoC.ty` null and fall back to the
    /// initializer expression's own type. For an integer const that default is
    /// the narrowing one: `const BIG = 5000000000;` became
    /// `static const int32_t big_BIG = 5000000000;` and C truncated it silently.
    /// Take the type the checker inferred instead (the i32 -> i64 -> u64 ladder
    /// in `checker.checkConsts`). Only concrete integer types are taken over:
    /// every other unannotated const keeps the previous `null` behaviour.
    fn inferredConstIntTy(self: *Self, cd: *const ast.ConstDecl) ?Ty {
        const p = self.program orelse return null;
        const ci = p.consts.get(cd.name) orelse return null;
        if (ci.ty == types.unknown_type) return null;
        // Require the checker to have seen a bare `comptime_int` initializer:
        // that is exactly the case the ladder rewrites, and it keeps this path
        // away from consts whose type comes from a name/aggregate/etc.
        const init_ty = p.typeOf(cd.value);
        if (init_ty == types.unknown_type) return null;
        switch (p.types.get(init_ty)) {
            .comptime_int => {},
            else => return null,
        }
        switch (p.types.get(ci.ty)) {
            .int => {},
            else => return null,
        }
        return self.tyFromTypeId(ci.ty) catch null;
    }

    fn addConst(self: *Self, m: ModuleInput, cd: *const ast.ConstDecl) !void {
        const info = try self.alloc.create(ConstInfoC);
        const ty: ?Ty = if (cd.ty) |tr| try self.tyFromRef(tr) else self.inferredConstIntTy(cd);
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
        // RFC-0019: `impl Container<i32> for Box<i32>` targets a generic
        // aggregate *instance*; its methods are provided per instance by the
        // checker (Program.aggregates/z_g_*), never attached to the generic base.
        if (impl.target_args.len != 0) return;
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

    fn errorPayloadTy(self: *Self, variant: []const u8) ?Ty {
        if (self.program) |p| {
            var it = p.error_sets.valueIterator();
            while (it.next()) |set| {
                if (set.*.variantOf(variant)) |v| {
                    if (v.payload) |pid| return self.tyFromTypeId(pid) catch null;
                }
            }
        }
        // Parser-only test path / ahead of checker: read the AST error-set decl.
        for (self.opts.modules) |m| {
            for (m.file.items) |item| switch (item) {
                .error_set_decl => |es| for (es.variants) |v| {
                    if (std.mem.eql(u8, v.name, variant)) {
                        if (v.payload) |tr| return self.tyFromRef(tr) catch null;
                    }
                },
                else => {},
            };
        }
        return null;
    }

    fn emitPayloadFitCheck(self: *Self, buf: *Buf, ctype: []const u8) !void {
        try self.line(buf, "_Static_assert(sizeof({s}) <= 16u, \"Z error payload exceeds 16-byte slot\");", .{ctype});
        try self.line(buf, "_Static_assert(_Alignof({s}) <= 8u, \"Z error payload alignment exceeds 8\");", .{ctype});
    }

    fn errorPayloadLit(self: *Self, buf: *Buf, variant: []const u8, arg: *const ast.Expr) !Val {
        const code = try self.errorCodeOf(variant);
        const pty = self.errorPayloadTy(variant) orelse {
            return self.cgErr("E0901", ast.exprSpan(arg), "codegen: error variant '{s}' has no payload type (checker E0606)", .{variant});
        };
        const av = try self.expr(buf, arg, pty);
        const cv = try self.coerce(av, pty);
        const pc = try self.cType(pty);
        try self.emitPayloadFitCheck(buf, pc);
        const pt = try self.tmp("z_epv");
        try self.line(buf, "{s} {s} = {s};", .{ pc, pt, cv.text });
        return .{ .text = try self.fmt("{d}u", .{code}), .ty = Ty.error_code, .err_payload = pt, .err_payload_ty = pty };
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
            .spawn_stmt => |x| try self.scanExprErrors(x.callee),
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
            .scope_block => |x| try self.scanBlockErrors(x.body),
            .comptime_block => |x| try self.scanBlockErrors(x.block),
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
        try top.put(try self.alloc.dupe(u8, name), .{
            .cname = cname,
            .ty = ty,
            .mutable = mutable,
            .decl_loop_depth = self.loop_depth,
        });
    }

    fn setLocalLenBase(self: *Self, name: []const u8, base: ?[]const u8) void {
        if (base == null) return;
        if (self.scopes.items.len == 0) return;
        const top = &self.scopes.items[self.scopes.items.len - 1];
        if (top.getPtr(name)) |loc| loc.len_base = base;
    }

    fn setLocalRange(self: *Self, name: []const u8, lo: i128, hi: i128) void {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].getPtr(name)) |loc| {
                loc.rmin = lo;
                loc.rmax = hi;
                return;
            }
        }
    }

    fn clearLocalRange(self: *Self, name: []const u8) void {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].getPtr(name)) |loc| {
                if (loc.invariant_ranges) return;
                loc.rmin = null;
                loc.rmax = null;
                loc.field_ranges = null;
                return;
            }
        }
    }

    /// Root local name of an lvalue expression (`a[i].f` -> "a").
    fn rootLocalName(self: *Self, e: *const ast.Expr) ?[]const u8 {
        switch (e.*) {
            .ident => |x| {
                if (self.lookupLocal(x.name) != null) return x.name;
                return null;
            },
            .field => |f| return self.rootLocalName(f.obj),
            .index => |i| return self.rootLocalName(i.obj),
            .slice_expr => |sl| return self.rootLocalName(sl.obj),
            .unwrap => |u| return self.rootLocalName(u.operand),
            .cast => |c| return self.rootLocalName(c.operand),
            else => return null,
        }
    }

    fn localPtr(self: *Self, name: []const u8) ?*Local {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].getPtr(name)) |p| return p;
        }
        return null;
    }

    fn localFieldRanges(self: *Self, name: []const u8) ?*RangeMap {
        if (self.lookupLocal(name)) |loc| return loc.field_ranges;
        return null;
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

    /// A destructor is the conventional `fn deinit(self: &mut T) -> void`.
    /// Other methods merely named `deinit` keep their ordinary call semantics.
    fn deinitMethod(self: *Self, ty: Ty) ?*FnInfo {
        const f = self.resolveMethod(ty, "deinit") orelse return null;
        if (!isVoid(f.ret) or f.params.len != 1 or !f.params[0].is_self) return null;
        const self_ty = f.params[0].ty;
        return switch (self_ty) {
            .ptr => |p| if (p.mutable and tyEql(p.child.*, ty)) f else null,
            else => null,
        };
    }

    /// True when a value owns something that must be destroyed. Slices and
    /// pointers are views/borrows, not owning containers; fixed arrays, optionals
    /// and successful error payloads own their contained values.
    fn needsDeinit(self: *Self, ty: Ty) bool {
        return switch (ty) {
            .named => if (self.aggForTy(ty)) |agg| blk: {
                if (self.deinitMethod(ty) != null) break :blk true;
                for (agg.fields) |fld| {
                    if (self.needsDeinit(fld.ty)) break :blk true;
                }
                break :blk false;
            } else false,
            .array => |a| self.needsDeinit(a.elem.*),
            .optional => |inner| self.needsDeinit(inner.*),
            .error_union => |inner| !isVoid(inner.*) and self.needsDeinit(inner.*),
            else => false,
        };
    }

    /// Emit the complete recursive destructor for an aggregate. The user's
    /// deinit runs first, then fields are destroyed in declaration order.
    fn destroyForAggregate(self: *Self, agg: *AggInfo) ![]const u8 {
        if (self.destroy_names.get(agg.c_name)) |name| return name;
        const name = try self.uniqueCName(try self.fmt("z_raii_{s}", .{agg.c_name}));
        try self.destroy_names.put(agg.c_name, name);
        const tc = try self.cType(.{ .named = agg.name });
        try self.protos.append(try self.fmt("static void {s}({s}* p);", .{ name, tc }));

        var body = Buf.init(self.alloc);
        const saved_indent = self.indent;
        self.indent = 0;
        defer self.indent = saved_indent;
        try self.line(&body, "static void {s}({s}* p) {{", .{ name, tc });
        self.indent += 1;
        const ty = Ty{ .named = agg.name };
        if (self.deinitMethod(ty)) |f| try self.line(&body, "{s}(p);", .{f.c_name});
        for (agg.fields) |fld| {
            try self.emitDestroyCode(&body, fld.ty, try self.fmt("p->{s}", .{try self.cIdent(fld.name)}), false);
        }
        self.indent -= 1;
        try self.line(&body, "}}", .{});
        try self.bodies.append(body.items);
        return name;
    }

    fn emitDestroyCode(self: *Self, buf: *Buf, ty: Ty, text: []const u8, raw_array: bool) anyerror!void {
        switch (ty) {
            .named => {
                const agg = self.aggForTy(ty) orelse return;
                if (!self.needsDeinit(ty)) return;
                const d = try self.destroyForAggregate(agg);
                try self.line(buf, "{s}(&({s}));", .{ d, text });
            },
            .optional => |inner| {
                if (!self.needsDeinit(inner.*)) return;
                try self.line(buf, "if (({s}).has) {{", .{text});
                self.indent += 1;
                try self.emitDestroyCode(buf, inner.*, try self.fmt("({s}).val", .{text}), false);
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            .error_union => |inner| {
                if (isVoid(inner.*) or !self.needsDeinit(inner.*)) return;
                try self.line(buf, "if (({s}).err == 0u) {{", .{text});
                self.indent += 1;
                try self.emitDestroyCode(buf, inner.*, try self.fmt("({s}).val", .{text}), false);
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            .array => |a| {
                if (!self.needsDeinit(a.elem.*)) return;
                const i = try self.tmp("z_di");
                try self.line(buf, "for (size_t {s} = {d}; {s} > 0; --{s}) {{", .{ i, a.len, i, i });
                self.indent += 1;
                const elem = if (raw_array)
                    try self.fmt("({s})[{s} - 1]", .{ text, i })
                else
                    try self.fmt("({s}).d[{s} - 1]", .{ text, i });
                try self.emitDestroyCode(buf, a.elem.*, elem, false);
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            },
            else => {},
        }
    }

    fn consumeOwner(self: *Self, buf: *Buf, v: Val, consumed_ty: Ty) !void {
        if (!self.needsDeinit(consumed_ty)) return;
        if (v.owner_flag) |flag| try self.line(buf, "{s} = false;", .{flag});
    }

    /// Materialise an owning call result so field/method access has a stable
    /// address. Its cleanup shares the defer stack, but is flushed at the end
    /// of the enclosing statement rather than at lexical scope exit. Moving the
    /// result into a local or parameter clears the same ownership flag.
    fn trackOwnedTemporary(self: *Self, buf: *Buf, v: Val) !Val {
        if (v.lvalue or v.owner_flag != null or !self.needsDeinit(v.ty)) return v;
        const temp = try self.declareTemp(buf, v.ty, "z_tmp");
        try self.line(buf, "{s} = {s};", .{ temp, v.text });
        const flag = try self.tmp("z_own");
        try self.line(buf, "bool {s} = true;", .{flag});
        var cleanup = Buf.init(self.alloc);
        const saved_indent = self.indent;
        self.indent = 0;
        defer self.indent = saved_indent;
        try self.line(&cleanup, "if ({s}) {{", .{flag});
        self.indent += 1;
        try self.line(&cleanup, "{s} = false;", .{flag});
        try self.emitDestroyCode(&cleanup, v.ty, temp, false);
        self.indent -= 1;
        try self.line(&cleanup, "}}", .{});
        try self.defer_stack.append(.{ .scope = self.scope_seq, .kind = .temporary, .code = cleanup.items });
        var out = v;
        out.text = temp;
        out.lvalue = true;
        out.stable = true;
        out.owner_flag = flag;
        return out;
    }

    /// Finish only expression temporaries, retaining ordinary defers and owning
    /// locals. Reverse order matches construction order; the guard also makes
    /// early-exit cleanup and explicit deinit harmless if cleanup is emitted
    /// again on an unreachable fallthrough path.
    fn finishTemporaries(self: *Self, buf: *Buf, base: usize) !void {
        var i = self.defer_stack.items.len;
        while (i > base) {
            i -= 1;
            if (self.defer_stack.items[i].kind != .temporary) continue;
            const code = self.defer_stack.items[i].code;
            try self.line(buf, "{{", .{});
            try self.raw(buf, code);
            try self.line(buf, "}}", .{});
            _ = self.defer_stack.orderedRemove(i);
        }
    }

    fn trackOwnedLocal(self: *Self, buf: *Buf, name: []const u8, cname: []const u8, ty: Ty) !void {
        if (!self.needsDeinit(ty)) return;
        const flag = try self.tmp("z_own");
        try self.line(buf, "bool {s} = true;", .{flag});
        var raw_array = false;
        if (self.localPtr(name)) |loc| {
            loc.owner_flag = flag;
            loc.deinit_fn = self.deinitMethod(ty);
            raw_array = loc.raw_array;
        }
        var cleanup = Buf.init(self.alloc);
        const saved_indent = self.indent;
        self.indent = 0;
        defer self.indent = saved_indent;
        try self.line(&cleanup, "if ({s}) {{", .{flag});
        self.indent += 1;
        try self.emitDestroyCode(&cleanup, ty, cname, raw_array);
        self.indent -= 1;
        try self.line(&cleanup, "}}", .{});
        try self.defer_stack.append(.{ .scope = self.scope_seq, .code = cleanup.items });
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

    // -- §8.4.3.4: while-loop induction range analysis ----------------------

    fn rangeFits(ty: Ty, lo: i128, hi: i128) bool {
        return intFits(ty, lo) and intFits(ty, hi);
    }

    /// Static length of a collection expression when known (array literal /
    /// array local / string literal / string const).
    fn collectionLenOf(self: *Self, e: *const ast.Expr) ?u64 {
        switch (e.*) {
            .ident => |x| {
                if (self.lookupLocal(x.name)) |loc| {
                    return switch (loc.ty) {
                        .array => |a| a.len,
                        else => null,
                    };
                }
                const c = self.resolveConst(self.cur_module, x.name) orelse return null;
                const cty = c.ty orelse null;
                if (cty) |t| {
                    switch (t) {
                        .array => |a| return a.len,
                        .str => {
                            return switch (c.decl.value.*) {
                                .string_lit => |lit| lit.text.len,
                                else => null,
                            };
                        },
                        else => return null,
                    }
                }
                return null;
            },
            .string_lit => |lit| return lit.text.len,
            .array_lit => |lit| return @intCast(lit.elems.len),
            else => return null,
        }
    }

    /// Product of all enclosing provable iteration counts (saturating to null
    /// on overflow/unknown), used for accumulator growth bounds.
    fn allLoopsIterations(self: *Self) ?i128 {
        var prod: i128 = 1;
        var any = false;
        for (self.loop_indices.items) |ctx| {
            const n = ctx.bound_count orelse return null;
            const m = @mulWithOverflow(prod, @as(i128, @intCast(n)));
            if (m[1] != 0) return null;
            prod = m[0];
            any = true;
        }
        return if (any) prod else 1;
    }

    /// Product of iteration counts for loops entered after a local's
    /// declaration (bounded accumulator growth per declaration lifetime).
    fn loopIterationsSince(self: *Self, decl_depth: u32) ?i128 {
        const from = @min(@as(usize, decl_depth), self.loop_indices.items.len);
        var prod: i128 = 1;
        for (self.loop_indices.items[from..]) |ctx| {
            const n = ctx.bound_count orelse return null;
            const m = @mulWithOverflow(prod, @as(i128, @intCast(n)));
            if (m[1] != 0) return null;
            prod = m[0];
        }
        return prod;
    }

    fn localDeclDepth(self: *Self, name: []const u8) ?u32 {
        const loc = self.lookupLocal(name) orelse return null;
        return loc.decl_loop_depth;
    }

    /// Innermost enclosing loop with a provable iteration count.
    fn enclosingLoopBound(self: *Self) ?u64 {
        var i = self.loop_indices.items.len;
        while (i > 0) {
            i -= 1;
            if (self.loop_indices.items[i].bound_count) |n| return n;
        }
        return null;
    }

    /// Range of the active induction variable `name`, if any.
    fn inductionRange(self: *Self, name: []const u8) ?Range {
        var i = self.loop_indices.items.len;
        while (i > 0) {
            i -= 1;
            const ctx = self.loop_indices.items[i];
            if (!std.mem.eql(u8, ctx.var_name, name)) continue;
            const upper = ctx.upper orelse continue;
            if (upper < ctx.lower) return .{ ctx.lower, ctx.lower };
            return .{ ctx.lower, upper };
        }
        return null;
    }

    fn simpleExprCText(self: *Self, e: *const ast.Expr) ?[]const u8 {
        return switch (e.*) {
            .ident => |x| blk: {
                if (self.lookupLocal(x.name)) |loc| break :blk loc.cname;
                if (self.resolveConst(self.cur_module, x.name)) |c| break :blk c.c_name;
                break :blk null;
            },
            else => null,
        };
    }

    fn constIntValue(self: *Self, e: *const ast.Expr) ?i128 {
        return switch (e.*) {
            .int_lit => |x| blk: {
                const cleaned = self.stripUnderscores(x.text) catch break :blk null;
                const v = std.fmt.parseInt(u64, cleaned, 0) catch break :blk null;
                break :blk @intCast(v);
            },
            .unary => |u| blk: {
                if (u.op != .neg) break :blk null;
                const v = self.constIntValue(u.operand) orelse break :blk null;
                break :blk -v;
            },
            .ident => |x| blk: {
                const c = self.resolveConst(self.cur_module, x.name) orelse break :blk null;
                break :blk self.constIntValue(c.decl.value);
            },
            else => null,
        };
    }

    /// Fold an integer-literal expression (`int_lit`, unary `-`, `+ - * / %`)
    /// to its value, with the same shapes and the same overflow/div-by-zero
    /// give-ups as `checker.ctTryConstValue`. Used only to re-derive the
    /// unannotated-`let` inference ladder, so codegen declares the same type
    /// the checker inferred.
    fn inferFoldInt(self: *Self, e: *const ast.Expr) ?i128 {
        switch (e.*) {
            .int_lit => |x| {
                const cleaned = self.stripUnderscores(x.text) catch return null;
                return std.fmt.parseInt(i128, cleaned, 0) catch null;
            },
            .unary => |u| {
                if (u.op != .neg) return null;
                const v = self.inferFoldInt(u.operand) orelse return null;
                if (v == std.math.minInt(i128)) return null;
                return -v;
            },
            .binary => |x| {
                const a = self.inferFoldInt(x.lhs) orelse return null;
                const b = self.inferFoldInt(x.rhs) orelse return null;
                switch (x.op) {
                    .add => {
                        const o = @addWithOverflow(a, b);
                        return if (o[1] != 0) null else o[0];
                    },
                    .sub => {
                        const o = @subWithOverflow(a, b);
                        return if (o[1] != 0) null else o[0];
                    },
                    .mul => {
                        const o = @mulWithOverflow(a, b);
                        return if (o[1] != 0) null else o[0];
                    },
                    .div => {
                        if (b == 0) return null;
                        return @divTrunc(a, b);
                    },
                    .mod => {
                        if (b == 0) return null;
                        return @rem(a, b);
                    },
                    else => return null,
                }
            },
            // A statements-free block is its tail (`let x = { 5000000000 };`).
            .block => |b| {
                if (b.stmts.len != 0) return null;
                const tail = b.tail orelse return null;
                return self.inferFoldInt(tail);
            },
            .unsafe_block => |x| {
                if (x.block.stmts.len != 0) return null;
                const tail = x.block.tail orelse return null;
                return self.inferFoldInt(tail);
            },
            else => return null,
        }
    }

    /// The declared/C type of an unannotated `let` whose initializer the checker
    /// typed `comptime_int` (i.e. exactly the bindings whose type came from the
    /// inference ladder). `null` when nothing is known or nothing fits, leaving
    /// the historical behaviour (the literal's own default) in place.
    fn inferInitIntTy(self: *Self, init_e: *const ast.Expr) ?Ty {
        if (!self.programTyIsComptimeInt(init_e)) return null;
        const v = self.inferFoldInt(init_e) orelse return null;
        return intInferTy(v);
    }

    fn lenBaseOf(self: *Self, e: *const ast.Expr) ?[]const u8 {
        return switch (e.*) {
            .builtin => |b| if (std.mem.eql(u8, b.name, "@len") and b.args.len == 1)
                self.simpleExprCText(b.args[0])
            else
                null,
            .field => |f| if (std.mem.eql(u8, f.name, "len")) self.simpleExprCText(f.obj) else null,
            else => null,
        };
    }

    fn containsAssignTo(self: *Self, st: *const ast.Stmt, name: []const u8) bool {
        switch (st.*) {
            .assign => |x| {
                switch (x.target.*) {
                    .ident => |id| if (std.mem.eql(u8, id.name, name)) return true,
                    else => {},
                }
                return self.containsAssignToInExpr(x.value, name);
            },
            .while_stmt => |x| {
                for (x.body.stmts) |s2| if (self.containsAssignTo(s2, name)) return true;
                return self.containsAssignToInExpr(x.cond, name);
            },
            .for_stmt => |x| {
                for (x.body.stmts) |s2| if (self.containsAssignTo(s2, name)) return true;
                return self.containsAssignToInExpr(x.iter, name);
            },
            .block_stmt => |x| {
                for (x.block.stmts) |s2| if (self.containsAssignTo(s2, name)) return true;
                return false;
            },
            .defer_stmt => |x| return self.containsAssignTo(x.body, name),
            .spawn_stmt => |x| return self.containsAssignToInExpr(x.callee, name),
            else => return false,
        }
    }

    fn containsAssignToInExpr(self: *Self, e: *const ast.Expr, name: []const u8) bool {
        _ = self;
        _ = e;
        _ = name;
        return false;
    }

    /// Body must only mutate the induction variable in its final `i += k`
    /// (or `i = i + k`) statement; everything before must leave it alone.
    fn bodyHasLinearIncrementOnly(self: *Self, body: *const ast.Block, name: []const u8) bool {
        if (body.stmts.len == 0) return false;
        var i: usize = 0;
        while (i + 1 < body.stmts.len) : (i += 1) {
            if (self.containsAssignTo(body.stmts[i], name)) return false;
        }
        const last = body.stmts[body.stmts.len - 1];
        const asg = switch (last.*) {
            .assign => |a| a,
            else => return false,
        };
        switch (asg.target.*) {
            .ident => |id| if (!std.mem.eql(u8, id.name, name)) return false,
            else => return false,
        }
        switch (asg.op) {
            .add, .sub => return true,
            .assign => {
                const b = switch (asg.value.*) {
                    .binary => |b| b,
                    else => return false,
                };
                if (b.op != .add and b.op != .sub) return false;
                return switch (b.lhs.*) {
                    .ident => |id| std.mem.eql(u8, id.name, name),
                    else => false,
                };
            },
            else => return false,
        }
    }

    /// Field target helper: `cells[i].v` -> ("cells", "v").
    const FieldTarget = struct { root: []const u8, name: []const u8 };

    fn fieldTarget(self: *Self, e: *const ast.Expr) ?FieldTarget {
        switch (e.*) {
            .field => |f| {
                const root = self.rootLocalName(f.obj) orelse return null;
                return .{ .root = root, .name = f.name };
            },
            else => return null,
        }
    }

    /// Compile-time value range of a simple expression given current range
    /// facts (used by the loop-invariant fixed point, §8.4.3.2/§8.4.3.4).
    fn staticRange(self: *Self, e: *const ast.Expr) ?Range {
        switch (e.*) {
            .int_lit => {
                if (self.constIntValue(e)) |v| return .{ v, v };
            },
            .char_lit => |c| return .{ @intCast(c.value), @intCast(c.value) },
            .ident => |x| {
                if (self.inductionRange(x.name)) |r| return r;
                if (self.lookupLocal(x.name)) |loc| {
                    if (loc.rmin != null and loc.rmax != null) return .{ loc.rmin.?, loc.rmax.? };
                }
                if (self.virtual_ranges.get(x.name)) |r| return r;
                if (self.constIntValue(e)) |v| return .{ v, v };
                if (self.resolveConst(self.cur_module, x.name)) |c| {
                    if (c.ty != null and c.ty.? == .str) return .{ 0, 255 };
                }
                return null;
            },
            .field => {
                const ft = self.fieldTarget(e) orelse return null;
                const loc = self.lookupLocal(ft.root) orelse return null;
                const fm = loc.field_ranges orelse return null;
                return fm.get(ft.name);
            },
            .index => |x| {
                // Element range of an aggregate local / nested aggregate value.
                if (x.obj.* == .ident) {
                    if (self.lookupLocal(x.obj.ident.name)) |loc| {
                        if (loc.rmin != null and loc.rmax != null) return .{ loc.rmin.?, loc.rmax.? };
                    }
                }
                // §8.4.3.2 M2-17: nested `m[i][j]` — the inner element range is
                // covered by the outer aggregate's scalar element range.
                if (self.staticRange(x.obj)) |r| return r;
                return null;
            },
            .cast => |c| {
                const inner = self.staticRange(c.operand) orelse return null;
                const ty = self.tyFromRef(c.ty) catch return null;
                if (intTyRange(ty)) |r| {
                    return .{ @max(inner[0], r.min), @min(inner[1], r.max) };
                }
                return null;
            },
            .unary => |u| {
                const inner = self.staticRange(u.operand) orelse return null;
                if (u.op == .neg) return .{ -inner[1], -inner[0] };
                if (u.op == .bit_not) return null;
                return null;
            },
            .binary => |b| {
                const l = self.staticRange(b.lhs) orelse return null;
                const r = self.staticRange(b.rhs) orelse return null;
                return switch (b.op) {
                    .add => .{ l[0] + r[0], l[1] + r[1] },
                    .sub => .{ l[0] - r[1], l[1] - r[0] },
                    .mul => blk: {
                        const p1 = l[0] * r[0];
                        const p2 = l[0] * r[1];
                        const p3 = l[1] * r[0];
                        const p4 = l[1] * r[1];
                        break :blk .{ @min(@min(p1, p2), @min(p3, p4)), @max(@max(p1, p2), @max(p3, p4)) };
                    },
                    .mod => blk: {
                        const d = self.constIntValue(b.rhs) orelse break :blk null;
                        if (d <= 0 or l[0] < 0) break :blk null;
                        break :blk .{ 0, @min(l[1], d - 1) };
                    },
                    .div => blk: {
                        const d = self.constIntValue(b.rhs) orelse break :blk null;
                        if (d <= 0 or l[0] < 0) break :blk null;
                        break :blk .{ @divTrunc(l[0], d), @divTrunc(l[1], d) };
                    },
                    .bit_and, .bit_or, .bit_xor => null,
                    else => null,
                };
            },
            .builtin => |b| {
                if (std.mem.eql(u8, b.name, "@len") and b.args.len == 1) {
                    if (self.collectionLenOf(b.args[0])) |n| return .{ @intCast(n), @intCast(n) };
                }
            },
            else => {},
        }
        return null;
    }

    fn refineBlock(self: *Self, b: *const ast.Block, changed: *bool, touched: *std.StringHashMap(void), nested_loop: *bool, mult: ?i128, done: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
        for (b.stmts) |st| try self.refineStmt(st, changed, touched, nested_loop, mult, done);
        if (b.tail) |t| try self.refineExpr(t, changed, touched);
    }

    fn refineExpr(self: *Self, e: *const ast.Expr, changed: *bool, touched: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
        _ = self;
        _ = e;
        _ = changed;
        _ = touched;
    }

    fn refineStmt(self: *Self, st: *const ast.Stmt, changed: *bool, touched: *std.StringHashMap(void), nested_loop: *bool, mult: ?i128, done: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
        switch (st.*) {
            .assign => |a| {
                if (self.fieldTarget(a.target)) |ft| {
                    const loc = self.localPtr(ft.root) orelse return;
                    try touched.put(try self.alloc.dupe(u8, ft.root), {});
                    if (a.op != .assign) {
                        if (loc.invariant_ranges) return;
                        // Compound writes into aggregate fields cannot be bounded here.
                        if (loc.field_ranges) |fm| {
                            if (fm.get(ft.name) != null) {
                                // Widen to "unknown" once; caller must not mark invariant.
                                loc.field_ranges = null;
                                changed.* = true;
                            }
                        }
                        return;
                    }
                    const r = self.staticRange(a.value) orelse {
                        if (loc.invariant_ranges) return; // outer fixed point already covers this
                        if (loc.field_ranges != null) {
                            loc.field_ranges = null;
                            changed.* = true;
                        }
                        return;
                    };
                    if (loc.field_ranges == null) {
                        const m = try self.alloc.create(RangeMap);
                        m.* = RangeMap.init(self.alloc);
                        loc.field_ranges = m;
                    }
                    const fm = loc.field_ranges.?;
                    if (fm.getPtr(ft.name)) |existing| {
                        const lo = @min(existing[0], r[0]);
                        const hi = @max(existing[1], r[1]);
                        if (lo != existing[0] or hi != existing[1]) {
                            existing.* = .{ lo, hi };
                            changed.* = true;
                        }
                    } else {
                        try fm.put(try self.alloc.dupe(u8, ft.name), r);
                        changed.* = true;
                    }
                    return;
                }
                // M2-20: scalar accumulators / counters. With a provable trip
                // count since the declaration (`k<ITERS` × inner `i<C`), the
                // value after the loop lies in init ± g*value_range, enabling
                // unchecked `count += 1` / `checksum += count`.
                const id = switch (a.target.*) {
                    .ident => |x| x,
                    else => return,
                };
                const loc = self.localPtr(id.name) orelse return;
                if (!isIntLike(loc.ty)) return;
                try touched.put(try self.alloc.dupe(u8, id.name), {});
                if (loc.invariant_ranges) return;
                if (mult == null) {
                    if (loc.rmin != null or loc.rmax != null) {
                        loc.rmin = null;
                        loc.rmax = null;
                        changed.* = true;
                    }
                    return;
                }
                const since = self.loopIterationsSince(loc.decl_loop_depth) orelse {
                    if (loc.rmin != null or loc.rmax != null) {
                        loc.rmin = null;
                        loc.rmax = null;
                        changed.* = true;
                    }
                    return;
                };
                const gmul = @mulWithOverflow(mult.?, since);
                if (gmul[1] != 0) return;
                const g = gmul[0];
                if (a.op == .add or a.op == .sub) {
                    if (done.contains(id.name)) return;
                    try done.put(try self.alloc.dupe(u8, id.name), {});
                    if (loc.rmin == null or loc.rmax == null) return;
                    const vr = self.staticRange(a.value) orelse return;
                    const lo_delta_mul = @mulWithOverflow(g, if (a.op == .add) vr[0] else -vr[1]);
                    const hi_delta_mul = @mulWithOverflow(g, if (a.op == .add) vr[1] else -vr[0]);
                    if (lo_delta_mul[1] != 0 or hi_delta_mul[1] != 0) return;
                    // Loop body may execute 0..g times.
                    const dlo = @min(@as(i128, 0), lo_delta_mul[0]);
                    const dhi = @max(@as(i128, 0), hi_delta_mul[0]);
                    const lo = @addWithOverflow(loc.rmin.?, dlo);
                    const hi = @addWithOverflow(loc.rmax.?, dhi);
                    if (lo[1] != 0 or hi[1] != 0) return;
                    if (!rangeFits(loc.ty, lo[0], hi[0])) return;
                    if (lo[0] != loc.rmin.? or hi[0] != loc.rmax.?) {
                        loc.rmin = lo[0];
                        loc.rmax = hi[0];
                        changed.* = true;
                    }
                } else if (a.op == .assign) {
                    const r = self.staticRange(a.value) orelse return;
                    if (loc.rmin == null or loc.rmax == null) {
                        loc.rmin = r[0];
                        loc.rmax = r[1];
                        changed.* = true;
                    } else {
                        const lo = @min(loc.rmin.?, r[0]);
                        const hi = @max(loc.rmax.?, r[1]);
                        if (lo != loc.rmin.? or hi != loc.rmax.?) {
                            loc.rmin = lo;
                            loc.rmax = hi;
                            changed.* = true;
                        }
                    }
                }
            },
            .block_stmt => |b| try self.refineBlock(b.block, changed, touched, nested_loop, mult, done),
            .expr_stmt => |x| {
                try self.refineExprStmt(x.expr, changed, touched, nested_loop, mult, done);
                try self.invalidateBorrowedLocals(x.expr, changed);
            },
            .while_stmt => |w| {
                nested_loop.* = true;
                // Trip count of this nested loop (if provable) multiplies the
                // per-execution multiplier for scalar accumulator ranges.
                var nested_mult: ?i128 = null;
                if (mult) |m| {
                    if (self.condTripCount(w.cond)) |c| {
                        const mm = @mulWithOverflow(m, @as(i128, @intCast(c)));
                        if (mm[1] == 0) nested_mult = mm[0];
                    }
                }
                try self.refineBlock(w.body, changed, touched, nested_loop, nested_mult, done);
            },
            .for_stmt => |f| {
                nested_loop.* = true;
                // Range not resolved here: treat executions as unknown for scalars.
                try self.refineBlock(f.body, changed, touched, nested_loop, null, done);
            },
            .defer_stmt => |d| try self.refineStmt(d.body, changed, touched, nested_loop, mult, done),
            else => {},
        }
    }

    /// Any `&`/`&mut` argument or mutable-receiver method call can write a local;
    /// drop its range facts so no proof depends on stale values.
    fn invalidateBorrowedLocals(self: *Self, e: *const ast.Expr, changed: *bool) std.mem.Allocator.Error!void {
        switch (e.*) {
            .call => |c| {
                for (c.args) |a| {
                    switch (a.*) {
                        .unary => |u| {
                            if (u.op == .addr_of or u.op == .addr_of_mut) {
                                if (self.rootLocalName(u.operand)) |nm| {
                                    if (self.localPtr(nm)) |loc| {
                                        if (loc.field_ranges != null or loc.rmin != null) {
                                            loc.rmin = null;
                                            loc.rmax = null;
                                            loc.field_ranges = null;
                                            loc.invariant_ranges = false;
                                            changed.* = true;
                                        }
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
                return;
            },
            .if_expr => |x| {
                for (x.branches) |br| {
                    try self.invalidateBorrowedLocals(br.cond, changed);
                    for (br.then.stmts) |st2| {
                        _ = st2;
                    }
                }
                return;
            },
            else => return,
        }
    }

    fn refineExprStmt(self: *Self, e: *const ast.Expr, changed: *bool, touched: *std.StringHashMap(void), nested_loop: *bool, mult: ?i128, done: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
        switch (e.*) {
            .if_expr => |x| {
                for (x.branches) |br| try self.refineBlock(br.then, changed, touched, nested_loop, mult, done);
                if (x.else_block) |eb| try self.refineBlock(eb, changed, touched, nested_loop, mult, done);
            },
            .match_expr => |x| {
                for (x.arms) |arm| try self.refineBlock(arm.body, changed, touched, nested_loop, mult, done);
            },
            .block => |b| try self.refineBlock(b, changed, touched, nested_loop, mult, done),
            .unsafe_block => |b| try self.refineBlock(b.block, changed, touched, nested_loop, mult, done),
            .scope_block => |b| try self.refineBlock(b.body, changed, touched, nested_loop, mult, done),
            .try_block => |b| try self.refineBlock(b.block, changed, touched, nested_loop, mult, done),
            else => {},
        }
    }

    /// Fixed-point refinement of aggregate field/element ranges for one loop
    /// body. On convergence the ranges cover every iteration and are marked
    /// `invariant_ranges` so emission may use them for overflow elimination.
    fn collectBodyRanges(self: *Self, b: *const ast.Block) void {
        for (b.stmts) |st| switch (st.*) {
            .let_decl => |d| {
                if (d.init) |init_expr| {
                    if (self.staticRange(init_expr)) |r| {
                        self.virtual_ranges.put(d.name, r) catch {};
                    }
                }
            },
            .block_stmt => |x| self.collectBodyRanges(x.block),
            .expr_stmt => |x| switch (x.expr.*) {
                .if_expr => |ife| {
                    for (ife.branches) |br| self.collectBodyRanges(br.then);
                    if (ife.else_block) |eb| self.collectBodyRanges(eb);
                },
                else => {},
            },
            else => {},
        };
    }

    /// Syntactic trip count for a nested `while` condition, usable during
    /// refinement (before inner loop variables are registered as locals).
    fn condTripCount(self: *Self, cond: *const ast.Expr) ?u64 {
        const bin = switch (cond.*) {
            .binary => |b| b,
            else => return null,
        };
        switch (bin.op) {
            .and_ => {
                const a = self.condTripCount(bin.lhs);
                const b = self.condTripCount(bin.rhs);
                if (a != null and b != null) return @min(a.?, b.?);
                return a orelse b;
            },
            .lt, .le => {
                if (bin.lhs.* == .binary) {
                    const sq = bin.lhs.binary;
                    if (sq.op == .mul and sq.lhs.* == .ident and sq.rhs.* == .ident and
                        std.mem.eql(u8, sq.lhs.ident.name, sq.rhs.ident.name))
                    {
                        const n = self.constIntValue(bin.rhs) orelse return null;
                        if (n <= 0) return null;
                        const lim: u128 = if (bin.op == .lt) @intCast(n - 1) else @intCast(n);
                        var root: u128 = 0;
                        while ((root + 1) * (root + 1) <= lim) root += 1;
                        return @intCast(root + 1);
                    }
                }
                if (bin.lhs.* != .ident) return null;
                if (self.constIntValue(bin.rhs)) |v| {
                    if (v < 0) return null;
                    return @intCast(if (bin.op == .lt) v else v + 1);
                }
                if (self.lenSourceOf(bin.rhs)) |src| {
                    return src.known_len orelse self.collectionLenOf(switch (bin.rhs.*) {
                        .builtin => |b| b.args[0],
                        .field => |f| f.obj,
                        else => return null,
                    });
                }
                return null;
            },
            else => return null,
        }
    }

    fn refineLoopInvariants(self: *Self, body: *const ast.Block) std.mem.Allocator.Error!void {
        if (self.loop_indices.items.len == 0) return;
        self.virtual_ranges.clearRetainingCapacity();
        self.collectBodyRanges(body);
        defer self.virtual_ranges.clearRetainingCapacity();
        var touched = std.StringHashMap(void).init(self.alloc);
        var scalar_done = std.StringHashMap(void).init(self.alloc);
        var stable = false;
        var nested_loop = false;
        var iter: u32 = 0;
        while (iter < 64) : (iter += 1) {
            var changed = false;
            try self.refineBlock(body, &changed, &touched, &nested_loop, 1, &scalar_done);
            if (!changed) {
                stable = true;
                break;
            }
        }
        var it = touched.iterator();
        while (it.next()) |entry| {
            const loc = self.localPtr(entry.key_ptr.*) orelse continue;
            const has_fields = loc.field_ranges != null;
            const has_scalar = loc.rmin != null or loc.rmax != null;
            if (stable and (has_fields or has_scalar)) {
                loc.invariant_ranges = true;
            } else if (has_fields or has_scalar) {
                loc.rmin = null;
                loc.rmax = null;
                loc.field_ranges = null;
                loc.invariant_ranges = false;
            }
        }
    }

    const Bounds = struct {
        name: ?[]const u8 = null,
        lower: ?i128 = null,
        upper: ?i128 = null,
        base_text: ?[]const u8 = null,
        count: ?u64 = null,
    };

    /// Extract a simple bound fact from `<var> <cmp> <bound>` conjuncts.
    fn simpleBounds(self: *Self, e: *const ast.Expr) Bounds {
        var b = Bounds{};
        const bin = switch (e.*) {
            .binary => |x| x,
            else => return b,
        };
        // §8.4.3.2 M2-17: `p * p < N` (N constant) proves p <= isqrt(N-1|N).
        if (bin.op == .lt or bin.op == .le) {
            if (bin.lhs.* == .binary) {
                const sq = bin.lhs.binary;
                if (sq.op == .mul and sq.lhs.* == .ident and sq.rhs.* == .ident and
                    std.mem.eql(u8, sq.lhs.ident.name, sq.rhs.ident.name))
                {
                    const nm = sq.lhs.ident.name;
                    const loc2 = self.lookupLocal(nm) orelse return b;
                    if (isIntLike(loc2.ty)) {
                        if (self.constIntValue(bin.rhs)) |n| {
                            if (n > 0) {
                                const lim: u128 = if (bin.op == .lt) @intCast(n - 1) else @intCast(n);
                                var root: u128 = 0;
                                while ((root + 1) * (root + 1) <= lim) root += 1;
                                const lower: i128 = @max(loc2.rmin orelse 0, 0);
                                const upper: i128 = @intCast(root);
                                if (upper >= lower) {
                                    b.name = nm;
                                    b.lower = lower;
                                    b.upper = upper;
                                    b.count = @intCast(upper - lower + 1);
                                }
                            }
                        }
                    }
                    return b;
                }
            }
        }
        const iv = switch (bin.lhs.*) {
            .ident => |x| x,
            else => return b,
        };
        b.name = iv.name;
        const loc = self.lookupLocal(iv.name) orelse return b;
        if (!isIntLike(loc.ty)) return b;
        switch (bin.op) {
            .lt, .le => {
                b.lower = loc.rmin orelse 0;
                if (b.lower.? < 0) b.lower = 0;
                if (self.constIntValue(bin.rhs)) |v| {
                    if (v < 0) return b;
                    b.upper = if (bin.op == .lt) v - 1 else v;
                    if (bin.op == .lt and v > 0) b.count = @intCast(v) else if (bin.op == .le) b.count = @intCast(v + 1);
                } else switch (bin.rhs.*) {
                    .builtin => |bl| {
                        if (bin.op != .lt) return b;
                        if (!std.mem.eql(u8, bl.name, "@len") or bl.args.len != 1) return b;
                        b.base_text = self.simpleExprCText(bl.args[0]);
                        b.count = self.collectionLenOf(bl.args[0]);
                        if (b.count) |c| b.upper = @intCast(c -| 1);
                    },
                    .field => |f| {
                        if (bin.op != .lt) return b;
                        if (!std.mem.eql(u8, f.name, "len")) return b;
                        b.base_text = self.simpleExprCText(f.obj);
                        b.count = self.collectionLenOf(f.obj);
                        if (b.count) |c| b.upper = @intCast(c -| 1);
                    },
                    .ident => |x| {
                        if (bin.op != .lt) return b;
                        const rl = self.lookupLocal(x.name) orelse return b;
                        b.base_text = rl.len_base;
                        b.count = rl.len_count;
                        if (b.count) |c| b.upper = @intCast(c -| 1);
                    },
                    else => {},
                }
            },
            .gt, .ge => {
                if (self.constIntValue(bin.rhs)) |v| {
                    b.lower = if (bin.op == .gt) v + 1 else v;
                    b.upper = loc.rmax;
                    if (b.upper) |u| {
                        if (u >= b.lower.?) b.count = @intCast(u - b.lower.? + 1);
                    }
                }
            },
            else => {},
        }
        return b;
    }

    fn mergeBounds(a: Bounds, b: Bounds) Bounds {
        if (a.name == null) return b;
        if (b.name == null) return a;
        if (!std.mem.eql(u8, a.name.?, b.name.?)) return a;
        var out = a;
        if (b.lower) |v| out.lower = if (out.lower) |x| @max(x, v) else v;
        if (b.upper) |v| out.upper = if (out.upper) |x| @min(x, v) else v;
        if (a.base_text == null) out.base_text = b.base_text;
        if (a.count == null) out.count = b.count else if (b.count) |bc| out.count = @min(out.count.?, bc);
        return out;
    }

    fn analyzeWhileInduction(self: *Self, cond: *const ast.Expr, body: *const ast.Block) ?LoopIndexCtx {
        var bounds = Bounds{};
        switch (cond.*) {
            .binary => |b| {
                if (b.op == .and_) {
                    bounds = mergeBounds(self.simpleBounds(b.lhs), self.simpleBounds(b.rhs));
                } else bounds = self.simpleBounds(cond);
            },
            else => return null,
        }
        const name = bounds.name orelse return null;
        const loc = self.lookupLocal(name) orelse return null;
        if (!isIntLike(loc.ty)) return null;
        if (!self.bodyHasLinearIncrementOnly(body, name)) return null;
        const lower: i128 = bounds.lower orelse 0;
        if (lower < 0) return null; // negative lower bounds do not prove idx >= 0
        var ctx = LoopIndexCtx{
            .var_name = name,
            .var_cname = loc.cname,
            .lower = lower,
            .upper = bounds.upper,
            .base_text = bounds.base_text,
        };
        if (ctx.upper) |u| {
            if (u >= lower) ctx.bound_count = @intCast(u - lower + 1);
        } else if (bounds.count) |c| {
            ctx.bound_count = c;
        }
        return ctx;
    }

    /// Parse `idx` = `var`, `var + k`, or `var - k`; returns (name, offset).
    fn indexOffset(self: *Self, idx: *const ast.Expr) ?struct { name: []const u8, off: i128 } {
        switch (idx.*) {
            .ident => |x| return .{ .name = x.name, .off = 0 },
            .binary => |b| {
                if (b.op != .add and b.op != .sub) return null;
                const id = switch (b.lhs.*) {
                    .ident => |x| x,
                    else => return null,
                };
                const k = self.constIntValue(b.rhs) orelse return null;
                return .{ .name = id.name, .off = if (b.op == .add) k else -k };
            },
            .cast => |c| return self.indexOffset(c.operand),
            else => return null,
        }
    }

    /// Is `base[idx]` provably in bounds because of an enclosing induction loop?
    fn loopIndexSafe(self: *Self, base_text: []const u8, idx_expr: *const ast.Expr, obj_ty: Ty, known_len: ?usize) bool {
        const key = self.indexOffset(idx_expr) orelse return false;
        const loc = self.lookupLocal(key.name) orelse return false;
        const eff = key.off;
        var i = self.loop_indices.items.len;
        while (i > 0) {
            i -= 1;
            const ctx = self.loop_indices.items[i];
            if (!std.mem.eql(u8, ctx.var_name, key.name)) continue;
            if (!std.mem.eql(u8, ctx.var_cname, loc.cname)) continue;
            if (ctx.lower + eff < 0) continue;
            const hi: ?i128 = if (ctx.upper) |u| u + eff else null;
            switch (obj_ty) {
                .array => |a| {
                    // Statically sized: prove the whole index range fits.
                    if (hi) |h| {
                        if (h < @as(i128, @intCast(a.len))) return true;
                    }
                },
                else => {
                    // Slice/str bound: `var < base.len` (offset must not increase).
                    if (ctx.base_text) |bt| {
                        if (std.mem.eql(u8, bt, base_text)) {
                            if (eff <= 0) return true;
                            if (hi) |h| {
                                if (known_len) |ln| {
                                    if (h < @as(i128, @intCast(ln))) return true;
                                }
                            }
                        }
                    } else if (hi) |h| {
                        if (known_len) |ln| {
                            if (h < @as(i128, @intCast(ln))) return true;
                        }
                    }
                },
            }
        }
        return false;
    }

    // -- §8.4.3.1 guard-aware BCE + §8.4.3.4 LICM-lite ---------------------

    const LenSrc = struct { base_text: []const u8, known_len: ?usize = null };

    fn lenSourceOf(self: *Self, e: *const ast.Expr) ?LenSrc {
        switch (e.*) {
            .builtin => |b| {
                if (!std.mem.eql(u8, b.name, "@len") or b.args.len != 1) return null;
                const base_text = self.simpleExprCText(b.args[0]) orelse return null;
                return .{ .base_text = base_text, .known_len = self.collectionLenOf(b.args[0]) };
            },
            .field => |f| {
                if (!std.mem.eql(u8, f.name, "len")) return null;
                const base_text = self.simpleExprCText(f.obj) orelse return null;
                return .{ .base_text = base_text, .known_len = self.collectionLenOf(f.obj) };
            },
            .ident => |x| {
                const loc = self.lookupLocal(x.name) orelse return null;
                const bt = loc.len_base orelse return null;
                return .{ .base_text = bt, .known_len = loc.len_count };
            },
            else => return null,
        }
    }

    /// Record bounds facts from a branch/loop condition (`and` conjunction only:
    /// every conjunct must hold for the then-branch).
    fn addGuardFacts(self: *Self, cond: *const ast.Expr) !void {
        switch (cond.*) {
            .binary => |b| switch (b.op) {
                .and_ => {
                    try self.addGuardFacts(b.lhs);
                    try self.addGuardFacts(b.rhs);
                },
                .lt => {
                    const id = switch (b.lhs.*) {
                        .ident => |x| x,
                        else => return,
                    };
                    const loc = self.lookupLocal(id.name) orelse return;
                    if (!isIntLike(loc.ty)) return;
                    if (self.lenSourceOf(b.rhs)) |src| {
                        try self.guard_facts.append(.{ .kind = .below_len, .idx_name = id.name, .base_text = src.base_text, .known_len = src.known_len });
                    } else if (self.constIntValue(b.rhs)) |c| {
                        // §8.4.3.1 M2-17: `i < C` with a fixed-size array whose
                        // dimension equals C is equivalent to `i < @len(x)`.
                        const bound: i128 = if (b.op == .lt) c else c + 1;
                        if (bound > 0) try self.guard_facts.append(.{ .kind = .below_const, .idx_name = id.name, .bound = bound });
                    }
                    if (loc.rmin) |lo| {
                        if (lo > 0) try self.guard_facts.append(.{ .kind = .lower, .idx_name = id.name, .lower = lo });
                    }
                },
                .le => {
                    // `i <= C` is equivalent to `i < C + 1`.
                    const id = switch (b.lhs.*) {
                        .ident => |x| x,
                        else => return,
                    };
                    const loc = self.lookupLocal(id.name) orelse return;
                    if (!isIntLike(loc.ty)) return;
                    if (self.constIntValue(b.rhs)) |c| {
                        const bound = c + 1;
                        if (bound > 0) try self.guard_facts.append(.{ .kind = .below_const, .idx_name = id.name, .bound = bound });
                    }
                },
                .gt, .ge => {
                    // `@len(base) > i` / `@len(base) >= i+?` — only strict `>` gives i < len.
                    if (b.op == .gt) {
                        if (self.lenSourceOf(b.lhs)) |src| {
                            const id = switch (b.rhs.*) {
                                .ident => |x| x,
                                else => null,
                            };
                            if (id) |x| {
                                const loc = self.lookupLocal(x.name) orelse return;
                                if (isIntLike(loc.ty)) {
                                    try self.guard_facts.append(.{ .kind = .below_len, .idx_name = x.name, .base_text = src.base_text, .known_len = src.known_len });
                                }
                            }
                        }
                    }
                    // `i >= c` / `i > c`: explicit lower bound for offset indexing.
                    const id2 = switch (b.lhs.*) {
                        .ident => |x| x,
                        else => return,
                    };
                    const loc2 = self.lookupLocal(id2.name) orelse return;
                    if (!isIntLike(loc2.ty)) return;
                    if (self.constIntValue(b.rhs)) |v| {
                        const lower = if (b.op == .ge) v else v + 1;
                        if (lower > 0) try self.guard_facts.append(.{ .kind = .lower, .idx_name = id2.name, .lower = lower });
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    fn truncateGuardFacts(self: *Self, save: usize) void {
        while (self.guard_facts.items.len > save) _ = self.guard_facts.pop();
    }

    fn invalidateGuardFacts(self: *Self, root: []const u8) void {
        for (self.guard_facts.items) |*f| {
            if (std.mem.eql(u8, f.idx_name, root) or (f.base_text.len != 0 and std.mem.eql(u8, f.base_text, root))) {
                f.valid = false;
            }
        }
    }

    fn invalidateAllGuardFacts(self: *Self) void {
        for (self.guard_facts.items) |*f| f.valid = false;
    }

    /// `base[idx]` is provably in bounds under an active guard fact.
    fn guardIndexSafe(self: *Self, base_text: []const u8, idx_expr: *const ast.Expr, obj_len: ?usize) bool {
        const key = self.indexOffset(idx_expr) orelse return false;
        var below = false;
        var lower: ?i128 = null;
        for (self.guard_facts.items) |f| {
            if (!f.valid) continue;
            if (!std.mem.eql(u8, f.idx_name, key.name)) continue;
            switch (f.kind) {
                .below_len => if (std.mem.eql(u8, f.base_text, base_text)) {
                    below = true;
                },
                .below_const => {
                    if (obj_len) |ln| {
                        if (@as(i128, @intCast(ln)) == f.bound) below = true;
                    }
                },
                .lower => lower = if (lower) |l| @max(l, f.lower) else f.lower,
            }
        }
        if (!below) return false;
        if (key.off > 0) return false;
        if (key.off < 0) {
            const need = -key.off;
            const lo = lower orelse return false;
            if (lo < need) return false;
        }
        return true;
    }

    fn lenHoistFor(self: *Self, base_text: []const u8) ?[]const u8 {
        var i = self.len_hoists.items.len;
        while (i > 0) {
            i -= 1;
            const h = self.len_hoists.items[i];
            if (std.mem.eql(u8, h.base_text, base_text)) return h.temp;
        }
        return null;
    }

    /// Is `base` a loop-invariant length source safe to hoist? Only immutable
    /// locals / consts, with no assignment to the root inside the loop body.
    fn hoistableLenBase(self: *Self, base_ast: *const ast.Expr, body: *const ast.Block) ?[]const u8 {
        const name = switch (base_ast.*) {
            .ident => |x| x.name,
            else => return null,
        };
        if (self.resolveConst(self.cur_module, name) != null) {
            return self.simpleExprCText(base_ast);
        }
        const loc = self.lookupLocal(name) orelse return null;
        if (loc.mutable) return null;
        // Conservative: no call (may mutate through &mut/methods) and no
        // assignment whose root is the base inside the loop body.
        if (self.blockHasCallOrRootAssign(body, name)) return null;
        return self.simpleExprCText(base_ast);
    }

    fn lenTextOfBase(self: *Self, base_ast: *const ast.Expr) ![]const u8 {
        const base = self.simpleExprCText(base_ast) orelse return error.Skip;
        // Resolve the length from the base expression's static type.
        const bv_ty: Ty = switch (base_ast.*) {
            .ident => |x| if (self.lookupLocal(x.name)) |l| l.ty else if (self.resolveConst(self.cur_module, x.name)) |c| (c.ty orelse Ty.unknown) else Ty.unknown,
            else => Ty.unknown,
        };
        // RFC-0015/M2-19b: `b: &Buf<i32,4>` — C access through a pointer must
        // use `->`; applies to both plain structs and generic instances.
        if (isPtrLike(bv_ty)) return self.fmt("({s})->len", .{base});
        return switch (bv_ty) {
            .array => |a| try self.fmt("{d}", .{a.len}),
            .str, .slice => try self.fmt("({s}).len", .{base}),
            else => try self.fmt("({s}).len", .{base}),
        };
    }

    /// Emit loop-invariant `@len(base)` / `base.len` temporaries for a while
    /// condition when the base is immutable and not mutated in the body.
    fn hoistLoopLengths(self: *Self, buf: *Buf, cond: *const ast.Expr, body: *const ast.Block) !void {
        var bases = std.ArrayList(*const ast.Expr).init(self.alloc);
        try self.collectLenBases(cond, &bases);
        for (bases.items) |base_ast| {
            const base_text = self.hoistableLenBase(base_ast, body) orelse continue;
            if (self.lenHoistFor(base_text) != null) continue;
            // Static arrays already have compile-time constant lengths.
            const bty: Ty = switch (base_ast.*) {
                .ident => |x| if (self.lookupLocal(x.name)) |l| l.ty else if (self.resolveConst(self.cur_module, x.name)) |c| (c.ty orelse Ty.unknown) else Ty.unknown,
                else => Ty.unknown,
            };
            if (bty == .array) continue;
            self.scope_seq += 1;
            const temp = try self.fmt("z_len_{d}", .{self.scope_seq});
            const len_text = self.lenTextOfBase(base_ast) catch continue;
            try self.line(buf, "size_t {s} = (size_t)({s});", .{ temp, len_text });
            try self.len_hoists.append(.{ .base_text = base_text, .temp = temp });
        }
    }

    fn exprHasCall(self: *Self, e: *const ast.Expr) bool {
        return switch (e.*) {
            .call => true,
            .binary => |b| self.exprHasCall(b.lhs) or self.exprHasCall(b.rhs),
            .unary => |u| self.exprHasCall(u.operand),
            .cast => |c| self.exprHasCall(c.operand),
            .field => |f| self.exprHasCall(f.obj),
            .index => |x| self.exprHasCall(x.obj) or self.exprHasCall(x.index),
            .slice_expr => |x| self.exprHasCall(x.obj) or (if (x.start) |s| self.exprHasCall(s) else false) or (if (x.end) |en| self.exprHasCall(en) else false),
            .try_expr => |x| self.exprHasCall(x.operand),
            .try_block => |x| self.blockHasAnyCall(x.block),
            .catch_expr => |x| self.exprHasCall(x.operand) or self.exprHasCall(x.handler),
            .orelse_expr => |x| self.exprHasCall(x.operand) or self.exprHasCall(x.fallback),
            .unwrap => |x| self.exprHasCall(x.operand),
            .enum_lit => |x| if (x.payload) |pl| self.exprHasCall(pl) else false,
            .struct_init => |x| blk: {
                for (x.fields) |f| if (self.exprHasCall(f.value)) break :blk true;
                break :blk false;
            },
            .array_lit => |x| blk: {
                for (x.elems) |el| if (self.exprHasCall(el)) break :blk true;
                break :blk false;
            },
            .builtin => |x| blk: {
                for (x.args) |a| if (self.exprHasCall(a)) break :blk true;
                break :blk false;
            },
            .if_expr => |x| blk: {
                for (x.branches) |br| {
                    if (self.exprHasCall(br.cond) or self.blockHasAnyCall(br.then)) break :blk true;
                }
                if (x.else_block) |eb| break :blk self.blockHasAnyCall(eb);
                break :blk false;
            },
            .match_expr => |x| blk: {
                if (self.exprHasCall(x.subject)) break :blk true;
                for (x.arms) |arm| if (self.blockHasAnyCall(arm.body)) break :blk true;
                break :blk false;
            },
            .block => |b| self.blockHasAnyCall(b),
            .unsafe_block => |x| self.blockHasAnyCall(x.block),
            .scope_block => |x| self.blockHasAnyCall(x.body),
            else => false,
        };
    }

    fn blockHasAnyCall(self: *Self, b: *const ast.Block) bool {
        for (b.stmts) |st| if (self.stmtHasAnyCall(st)) return true;
        if (b.tail) |t| return self.exprHasCall(t);
        return false;
    }

    fn stmtHasAnyCall(self: *Self, st: *const ast.Stmt) bool {
        switch (st.*) {
            .let_decl => |x| if (x.init) |i| return self.exprHasCall(i),
            .expr_stmt => |x| return self.exprHasCall(x.expr),
            .assign => |x| return self.exprHasCall(x.target) or self.exprHasCall(x.value),
            .return_stmt => |x| if (x.value) |v| return self.exprHasCall(v),
            .while_stmt => |x| return self.exprHasCall(x.cond) or self.blockHasAnyCall(x.body),
            .for_stmt => |x| return self.exprHasCall(x.iter) or self.blockHasAnyCall(x.body),
            .block_stmt => |x| return self.blockHasAnyCall(x.block),
            .defer_stmt => |x| return self.stmtHasAnyCall(x.body),
            .spawn_stmt => |x| return self.exprHasCall(x.callee),
            .break_stmt, .continue_stmt => {},
        }
        return false;
    }

    fn exprAssignsRoot(self: *Self, e: *const ast.Expr, name: []const u8) bool {
        switch (e.*) {
            .if_expr => |x| {
                for (x.branches) |br| {
                    if (self.exprAssignsRoot(br.cond, name) or self.blockAssignsRoot(br.then, name)) return true;
                }
                if (x.else_block) |eb| return self.blockAssignsRoot(eb, name);
            },
            .match_expr => |x| {
                if (self.exprAssignsRoot(x.subject, name)) return true;
                for (x.arms) |arm| if (self.blockAssignsRoot(arm.body, name)) return true;
            },
            .block => |b| return self.blockAssignsRoot(b, name),
            .unsafe_block => |x| return self.blockAssignsRoot(x.block, name),
            .scope_block => |x| return self.blockAssignsRoot(x.body, name),
            .call => |c| {
                for (c.args) |a| if (self.exprAssignsRoot(a, name)) return true;
            },
            .builtin => |x| {
                for (x.args) |a| if (self.exprAssignsRoot(a, name)) return true;
            },
            .binary => |b| return self.exprAssignsRoot(b.lhs, name) or self.exprAssignsRoot(b.rhs, name),
            .unary => |u| return self.exprAssignsRoot(u.operand, name),
            .cast => |c| return self.exprAssignsRoot(c.operand, name),
            .field => |f| return self.exprAssignsRoot(f.obj, name),
            .index => |x| return self.exprAssignsRoot(x.obj, name) or self.exprAssignsRoot(x.index, name),
            else => return false,
        }
        return false;
    }

    fn blockAssignsRoot(self: *Self, b: *const ast.Block, name: []const u8) bool {
        for (b.stmts) |st| if (self.stmtAssignsRoot(st, name)) return true;
        if (b.tail) |t| return self.exprAssignsRoot(t, name);
        return false;
    }

    fn stmtAssignsRoot(self: *Self, st: *const ast.Stmt, name: []const u8) bool {
        switch (st.*) {
            .assign => |x| {
                if (self.rootLocalName(x.target)) |r| if (std.mem.eql(u8, r, name)) return true;
                return self.exprAssignsRoot(x.target, name) or self.exprAssignsRoot(x.value, name);
            },
            .let_decl => |x| if (x.init) |i| return self.exprAssignsRoot(i, name),
            .expr_stmt => |x| return self.exprAssignsRoot(x.expr, name),
            .return_stmt => |x| if (x.value) |v| return self.exprAssignsRoot(v, name),
            .while_stmt => |x| return self.exprAssignsRoot(x.cond, name) or self.blockAssignsRoot(x.body, name),
            .for_stmt => |x| return self.exprAssignsRoot(x.iter, name) or self.blockAssignsRoot(x.body, name),
            .block_stmt => |x| return self.blockAssignsRoot(x.block, name),
            .defer_stmt => |x| return self.stmtAssignsRoot(x.body, name),
            .spawn_stmt => |x| return self.exprAssignsRoot(x.callee, name),
            .break_stmt, .continue_stmt => {},
        }
        return false;
    }

    fn blockHasCallOrRootAssign(self: *Self, b: *const ast.Block, name: []const u8) bool {
        return self.blockHasAnyCall(b) or self.blockAssignsRoot(b, name);
    }

    fn collectLenBases(self: *Self, e: *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) !void {
        switch (e.*) {
            .builtin => |b| {
                if (std.mem.eql(u8, b.name, "@len") and b.args.len == 1) try out.append(b.args[0]);
                for (b.args) |a| try self.collectLenBases(a, out);
            },
            .field => |f| {
                if (std.mem.eql(u8, f.name, "len")) try out.append(f.obj);
                try self.collectLenBases(f.obj, out);
            },
            .binary => |b| {
                try self.collectLenBases(b.lhs, out);
                try self.collectLenBases(b.rhs, out);
            },
            .unary => |u| try self.collectLenBases(u.operand, out),
            .cast => |c| try self.collectLenBases(c.operand, out),
            .call => |c| {
                try self.collectLenBases(c.callee, out);
                for (c.args) |a| try self.collectLenBases(a, out);
            },
            .index => |x| {
                try self.collectLenBases(x.obj, out);
                try self.collectLenBases(x.index, out);
            },
            .if_expr => |x| for (x.branches) |br| try self.collectLenBases(br.cond, out),
            else => {},
        }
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
            .comptime_block => expect orelse Ty{ .int = .{ .bits = 64, .signed = true } },
            .self_ref => self.self_ty orelse Ty.unknown,
            .ident => |x| blk: {
                if (std.mem.startsWith(u8, x.name, "error.")) break :blk Ty.error_code;
                if (self.resolveConst(self.cur_module, x.name)) |c| {
                    if (c.ty) |t| break :blk t;
                    break :blk self.inferExprTy(c.decl.value, null) catch Ty.unknown;
                }
                if (self.resolveFn(self.cur_module, x.name)) |f| {
                    if (!f.is_method and f.decl.generics.len == 0) break :blk self.fnValueTy(f) catch Ty.unknown;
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
            // RFC-0009: scope yields void in M2-9a.
            .scope_block => Ty.void,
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
            // RFC-0007: methods with their own type parameters are monomorphized
            // as standalone instantiations ("Norm$i32.with$str"), not here.
            if (mdecl.generics.len != 0) continue;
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
            try code.writer().print("  {s};\n", .{try self.cDeclarator(fld.ty, try self.cIdent(fld.name))});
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

    // -- RFC-0006: dyn dispatch ---------------------------------------------

    fn dynIfaceOfTy(self: *Self, ty: Ty) ?[]const u8 {
        _ = self;
        return switch (ty) {
            .named => |n| dynIfaceOfName(n),
            else => null,
        };
    }

    fn dynCName(self: *Self, iface: []const u8) ![]const u8 {
        return self.fmt("z_dyn_{s}", .{try self.sanitize(iface)});
    }

    fn vtTypeCName(self: *Self, iface: []const u8) ![]const u8 {
        return self.fmt("z_vt_{s}", .{try self.sanitize(iface)});
    }

    fn ifaceInfoOf(self: *Self, iface: []const u8) ?*const types.InterfaceInfo {
        const p = self.program orelse return null;
        return p.interfaces.get(iface);
    }

    /// Vtable slot layout: interface declaration order, receiver as `void*`,
    /// remaining params/return mapped to C types (Self beyond the receiver is
    /// not dyn-compatible: E0706 from the checker, E0901 as a backend guard).
    fn interfaceSlots(self: *Self, iface: []const u8) ![]SlotInfo {
        if (self.dyn_slots.get(iface)) |slots| return slots;
        const info = self.ifaceInfoOf(iface) orelse
            return self.cgErr("E0901", .{}, "codegen: dyn interface '{s}' was not recorded by the checker", .{iface});
        var slots = std.ArrayList(SlotInfo).init(self.alloc);
        for (info.method_names) |mname| {
            const mdecl = info.methods.get(mname) orelse
                return self.cgErr("E0901", .{}, "codegen: interface '{s}' method '{s}' has no declaration", .{ iface, mname });
            // Self may only appear as the receiver for dyn-compatible interfaces.
            for (mdecl.params, 0..) |prm, i| {
                if (i == 0 and prm.is_self) continue;
                if (typeRefHasSelf(prm.ty)) {
                    return self.cgErr("E0901", mdecl.span, "codegen: interface '{s}' is not dyn-compatible: 'Self' in parameter of '{s}' (E0706)", .{ iface, mname });
                }
            }
            if (mdecl.ret) |r| {
                if (typeRefHasSelf(r)) {
                    return self.cgErr("E0901", mdecl.span, "codegen: interface '{s}' is not dyn-compatible: 'Self' in return of '{s}' (E0706)", .{ iface, mname });
                }
            }
            const ret_ty: Ty = if (mdecl.ret) |r| try self.tyFromRef(r) else Ty.void;
            const ret_c = try self.cType(ret_ty);
            var params = std.ArrayList([]const u8).init(self.alloc);
            for (mdecl.params, 0..) |prm, i| {
                if (i == 0 and prm.is_self) continue;
                const pty = try self.tyFromRef(prm.ty);
                try params.append(try self.cType(pty));
            }
            try slots.append(.{ .name = mname, .ret_c = ret_c, .params_c = params.items });
        }
        const result = slots.items;
        try self.dyn_slots.put(try self.alloc.dupe(u8, iface), result);
        return result;
    }

    fn ensureDyn(self: *Self, iface: []const u8) ![]const u8 {
        const dyn_c = try self.dynCName(iface);
        if (self.dyn_done.contains(iface)) return dyn_c;
        try self.dyn_done.put(try self.alloc.dupe(u8, iface), {});
        const vt_c = try self.vtTypeCName(iface);
        const slots = try self.interfaceSlots(iface);
        var code = Buf.init(self.alloc);
        try code.writer().print("typedef struct {s} {{\n", .{vt_c});
        for (slots, 0..) |slot, i| {
            try code.writer().print("  {s} (*slot{d})(void*", .{ slot.ret_c, i });
            for (slot.params_c) |pc| try code.writer().print(", {s}", .{pc});
            try code.writer().print(");\n", .{});
        }
        try code.writer().print("  uint32_t vt_version;\n}} {s};", .{vt_c});
        try self.addUnit(vt_c, code.items);
        const dyn_code = try self.fmt("typedef struct {s} {{ void* ptr; const {s}* vt; }} {s};", .{ dyn_c, vt_c, dyn_c });
        try self.addUnit(dyn_c, dyn_code);
        return dyn_c;
    }

    fn prepareDyn(self: *Self) !void {
        const p = self.program orelse return;
        var ifaces = std.ArrayList([]const u8).init(self.alloc);
        var it = p.dyn_interfaces.iterator();
        while (it.next()) |entry| try ifaces.append(entry.key_ptr.*);
        std.mem.sort([]const u8, ifaces.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (ifaces.items) |iface| {
            _ = try self.ensureDyn(iface);
            const slots = try self.interfaceSlots(iface);
            const vt_type = try self.vtTypeCName(iface);
            const dyn_c = try self.dynCName(iface);
            for (p.impls.items) |*impl| {
                if (!std.mem.eql(u8, impl.interface, iface)) continue;
                const key = try self.fmt("{s}\x00{s}", .{ iface, impl.target });
                if (self.dyn_vt_names.contains(key)) continue;
                const target_last = try self.lastPathComponent(impl.target);
                // RFC-0019: the target may be a generic aggregate *instance*
                // (`Box$i32`), whose typedef/methods live in inst_aggs (while
                // plain structs live in aggs).
                const target_agg = self.aggs.get(target_last) orelse self.inst_aggs.get(target_last);
                var target_c: []const u8 = undefined;
                if (target_agg) |agg| {
                    if (self.inst_aggs.get(target_last) != null) _ = try self.ensureInstAgg(target_last);
                    target_c = agg.c_name;
                } else {
                    target_c = try self.ensureNamed(impl.target);
                }
                const vt = try self.alloc.create(DynVt);
                const vt_c = try self.uniqueCName(try self.fmt("z_vt_{s}_{s}", .{
                    try self.sanitize(iface), try self.sanitize(target_last),
                }));
                try self.dyn_vt_names.put(key, vt_c);
                var thunks = std.ArrayList(ThunkInfo).init(self.alloc);
                for (slots) |slot| {
                    // Locate the implementing method by interface method name.
                    var impl_method: ?types.ImplMethod = null;
                    for (impl.methods) |m| {
                        if (std.mem.eql(u8, m.name, slot.name)) impl_method = m;
                    }
                    const im = impl_method orelse
                        return self.cgErr("E0901", .{}, "codegen: impl '{s} for {s}' is missing method '{s}' (checker should report)", .{ iface, target_last, slot.name });
                    var callee: []const u8 = "";
                    var concrete_params: usize = 0;
                    if (target_agg) |agg| {
                        if (agg.methods.get(slot.name)) |f| {
                            callee = f.c_name;
                            concrete_params = if (f.params.len > 0 and f.params[0].is_self) f.params.len - 1 else f.params.len;
                        }
                    }
                    if (callee.len == 0) {
                        if (p.fn_sigs.get(im.fn_key)) |sig| {
                            // Generic aggregate instances use the z_g_ scheme.
                            if (std.mem.indexOfScalar(u8, target_last, '$') != null) {
                                callee = try self.fmt("z_g_{s}_{s}", .{ try self.sanitize(target_last), try self.sanitize(slot.name) });
                            } else {
                                callee = try self.fmt("z_{s}_{s}", .{ try self.sanitize(target_last), try self.sanitize(slot.name) });
                            }
                            concrete_params = if (sig.params.len > 0) sig.params.len - 1 else sig.params.len;
                        } else {
                            return self.cgErr("E0901", .{}, "codegen: no concrete method for '{s}.{s}' (fn_sigs['{s}'] missing)", .{ target_last, slot.name, im.fn_key });
                        }
                    }
                    if (concrete_params != slot.params_c.len) {
                        return self.cgErr("E0901", .{}, "codegen: impl '{s} for {s}' method '{s}' arity mismatch (checker should report)", .{ iface, target_last, slot.name });
                    }
                    const thunk_c = try self.uniqueCName(try self.fmt("z_vt_{s}_{s}_{s}", .{
                        try self.sanitize(iface), try self.sanitize(target_last), try self.sanitize(slot.name),
                    }));
                    try thunks.append(.{
                        .name = thunk_c,
                        .method = slot.name,
                        .callee = callee,
                        .ret_c = slot.ret_c,
                        .params_c = slot.params_c,
                    });
                }
                vt.* = .{
                    .iface = iface,
                    .target = target_last,
                    .target_c = target_c,
                    .vt_c = vt_c,
                    .vt_type_c = vt_type,
                    .dyn_c = dyn_c,
                    .thunks = thunks.items,
                };
                try self.dyn_vts.append(vt);
            }
        }
    }

    fn emitDynArtifacts(self: *Self) !void {
        for (self.dyn_vts.items) |vt| {
            if (!self.dyn_vt_used.contains(vt.vt_c)) continue;
            for (vt.thunks) |th| {
                var out = Buf.init(self.alloc);
                try out.writer().print("static {s} {s}(void* self", .{ th.ret_c, th.name });
                for (th.params_c, 0..) |pc, i| {
                    try out.writer().print(", {s} a{d}", .{ pc, i });
                }
                try out.writer().print(") {{\n", .{});
                const is_void = std.mem.eql(u8, th.ret_c, "void");
                if (!is_void) try out.writer().print("  return ", .{});
                if (is_void) try out.writer().print("  ", .{});
                try out.writer().print("{s}(({s}*)self", .{ th.callee, vt.target_c });
                for (th.params_c, 0..) |_, i| try out.writer().print(", a{d}", .{i});
                try out.writer().print(");\n}}\n", .{});
                try self.bodies.append(try self.alloc.dupe(u8, out.items));
            }
            var vt_buf = Buf.init(self.alloc);
            try vt_buf.writer().print("static const {s} {s} = {{\n", .{ vt.vt_type_c, vt.vt_c });
            for (vt.thunks, 0..) |th, i| {
                try vt_buf.writer().print("  .slot{d} = {s},\n", .{ i, th.name });
            }
            try vt_buf.writer().print("  .vt_version = Z_VT_VERSION,\n}};\n", .{});
            try self.bodies.append(try self.alloc.dupe(u8, vt_buf.items));
        }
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
        if (self.inst_fns.get(inst.mangled)) |existing| return existing;
        const fd = inst.fn_decl orelse
            return self.cgErr("E0901", .{}, "codegen: instantiation '{s}' has no fn_decl", .{inst.mangled});
        // RFC-0007: generic method instantiation — base_name is
        // "<aggregate-instance>.<method>", so it is emitted as a method whose
        // `self` is the instantiated aggregate.
        const dot = std.mem.indexOfScalar(u8, inst.base_name, '.');
        const self_agg: ?[]const u8 = if (dot) |d| inst.base_name[0..d] else null;
        const is_method = self_agg != null;
        var mod = self.opts.modules[0];
        if (self_agg) |sn| {
            if (self.inst_aggs.get(sn)) |agg_i| {
                mod = .{ .name = agg_i.module, .path = self.modulePathOf(agg_i.module), .file = self.opts.modules[0].file };
            }
        } else if (self.findAnyFnByName(inst.base_name)) |b| {
            mod = .{ .name = b.module, .path = b.module_path, .file = self.opts.modules[0].file };
        }
        const info = try self.makeFn(mod, fd, is_method, self_agg);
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
        for (self.inst_enum_order.items) |en| {
            if (self.instBaseKept(en.name)) _ = try self.ensureInstEnum(en.name);
        }
        for (self.inst_agg_order.items) |agg| {
            if (self.instBaseKept(agg.name)) _ = try self.ensureInstAgg(agg.name);
        }
    }

    // -- M3-4 §19.1/§19.2: per-function coverage instrumentation ----------------

    // M3-6: collect executable statement spans per (file,line), stable sorted.
    fn addCovLine(self: *Self, path: []const u8, ln: u32) !void {
        if (ln == 0) return;
        const key = try self.fmt("{s}\x00{d}", .{ path, ln });
        if (self.cov_line_index.contains(key)) return;
        try self.cov_line_index.put(key, 0);
        try self.cov_lines.append(.{ .path = path, .line = ln });
    }

    fn addCovBranch(self: *Self, path: []const u8, ln: u32) !void {
        if (ln == 0) return;
        const key = try self.fmt("{s}\x00{d}", .{ path, ln });
        if (self.cov_br_index.contains(key)) return;
        try self.cov_br_index.put(key, 0);
        try self.cov_brs.append(.{ .path = path, .line = ln });
    }

    fn covBranchOf(self: *Self, path: []const u8, ln: u32) ?u32 {
        const key = self.fmt("{s}\x00{d}", .{ path, ln }) catch return null;
        return self.cov_br_index.get(key);
    }

    fn collectCovBlock(self: *Self, b: *const ast.Block, path: []const u8) anyerror!void {
        for (b.stmts) |st| try self.collectCovStmt(st, path);
        if (b.tail) |t| try self.collectCovExpr(t, path);
    }

    fn collectCovStmt(self: *Self, st: *const ast.Stmt, path: []const u8) anyerror!void {
        switch (st.*) {
            .let_decl => |x| if (x.init) |i| try self.collectCovExpr(i, path),
            .expr_stmt => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                try self.collectCovExpr(x.expr, path);
            },
            .assign => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                try self.collectCovExpr(x.target, path);
                try self.collectCovExpr(x.value, path);
            },
            .return_stmt => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                if (x.value) |v| try self.collectCovExpr(v, path);
            },
            .break_stmt, .continue_stmt => try self.addCovLine(path, ast.stmtSpan(st).line),
            .defer_stmt => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                try self.collectCovStmt(x.body, path);
            },
            .while_stmt => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                try self.addCovBranch(path, ast.stmtSpan(st).line);
                try self.collectCovExpr(x.cond, path);
                try self.collectCovBlock(x.body, path);
            },
            .for_stmt => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                try self.addCovBranch(path, ast.stmtSpan(st).line);
                try self.collectCovExpr(x.iter, path);
                try self.collectCovBlock(x.body, path);
            },
            .block_stmt => |x| try self.collectCovBlock(x.block, path),
            .spawn_stmt => |x| {
                try self.addCovLine(path, ast.stmtSpan(st).line);
                try self.collectCovExpr(x.callee, path);
            },
        }
    }

    fn collectCovExpr(self: *Self, e: *const ast.Expr, path: []const u8) anyerror!void {
        switch (e.*) {
            .ident, .self_ref, .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .null_lit => {},
            .comptime_block => {},
            .call => |x| {
                try self.collectCovExpr(x.callee, path);
                for (x.args) |a| try self.collectCovExpr(a, path);
            },
            .binary => |x| {
                try self.collectCovExpr(x.lhs, path);
                try self.collectCovExpr(x.rhs, path);
            },
            .unary => |x| try self.collectCovExpr(x.operand, path),
            .cast => |x| try self.collectCovExpr(x.operand, path),
            .field => |x| try self.collectCovExpr(x.obj, path),
            .index => |x| {
                try self.collectCovExpr(x.obj, path);
                try self.collectCovExpr(x.index, path);
            },
            .slice_expr => |x| {
                try self.collectCovExpr(x.obj, path);
                if (x.start) |v| try self.collectCovExpr(v, path);
                if (x.end) |v| try self.collectCovExpr(v, path);
            },
            .try_expr => |x| try self.collectCovExpr(x.operand, path),
            .try_block => |x| try self.collectCovBlock(x.block, path),
            .catch_expr => |x| {
                try self.collectCovExpr(x.operand, path);
                try self.collectCovExpr(x.handler, path);
            },
            .orelse_expr => |x| {
                try self.collectCovExpr(x.operand, path);
                try self.collectCovExpr(x.fallback, path);
            },
            .unwrap => |x| try self.collectCovExpr(x.operand, path),
            .enum_lit => |x| if (x.payload) |p| try self.collectCovExpr(p, path),
            .struct_init => |x| for (x.fields) |f| try self.collectCovExpr(f.value, path),
            .array_lit => |x| for (x.elems) |el| try self.collectCovExpr(el, path),
            .builtin => |x| for (x.args) |a| try self.collectCovExpr(a, path),
            .if_expr => |x| {
                for (x.branches) |br| {
                    try self.addCovBranch(path, ast.exprSpan(br.cond).line);
                    try self.collectCovExpr(br.cond, path);
                    try self.collectCovBlock(br.then, path);
                }
                if (x.else_block) |eb| try self.collectCovBlock(eb, path);
            },
            .match_expr => |x| {
                try self.collectCovExpr(x.subject, path);
                for (x.arms) |arm| try self.collectCovBlock(arm.body, path);
            },
            .block => |b| try self.collectCovBlock(b, path),
            .unsafe_block => |x| try self.collectCovBlock(x.block, path),
            .scope_block => |x| try self.collectCovBlock(x.body, path),
        }
    }

    fn collectCovLinesForFn(self: *Self, f: *FnInfo) anyerror!void {
        const body = f.decl.body orelse return;
        try self.collectCovBlock(body, f.module_path);
    }

    fn covLineOf(self: *Self, path: []const u8, ln: u32) ?u32 {
        const key = self.fmt("{s}\x00{d}", .{ path, ln }) catch return null;
        return self.cov_line_index.get(key);
    }

    fn emitCoverageDecls(self: *Self) !void {
        if (self.cov_fns.items.len == 0) return;
        std.mem.sort(*FnInfo, self.cov_fns.items, {}, struct {
            fn lt(_: void, a: *FnInfo, b: *FnInfo) bool {
                return std.mem.lessThan(u8, a.c_name, b.c_name);
            }
        }.lt);
        var g = Buf.init(self.alloc);
        const w = g.writer();
        const n = self.cov_fns.items.len;
        // Assign indices after stable sort (c_name is unique).
        for (self.cov_fns.items, 0..) |f, i| try self.cov_index.put(f.c_name, @intCast(i));
        // M3-6: collect executable statement lines (file,line), dedup+stable sort.
        for (self.cov_fns.items) |f| try self.collectCovLinesForFn(f);
        std.mem.sort(CovLine, self.cov_lines.items, {}, struct {
            fn lt(_: void, a: CovLine, b: CovLine) bool {
                if (!std.mem.eql(u8, a.path, b.path)) return std.mem.lessThan(u8, a.path, b.path);
                return a.line < b.line;
            }
        }.lt);
        const nl = self.cov_lines.items.len;
        for (self.cov_lines.items, 0..) |cl, i| {
            const key = try self.fmt("{s}\x00{d}", .{ cl.path, cl.line });
            try self.cov_line_index.put(key, @intCast(i));
        }
        // M3-7: branch/condition counters (file,line), dedup + stable sort.
        std.mem.sort(CovBranch, self.cov_brs.items, {}, struct {
            fn lt(_: void, a: CovBranch, b: CovBranch) bool {
                if (!std.mem.eql(u8, a.path, b.path)) return std.mem.lessThan(u8, a.path, b.path);
                return a.line < b.line;
            }
        }.lt);
        const nb = self.cov_brs.items.len;
        for (self.cov_brs.items, 0..) |cb, i| {
            const key = try self.fmt("{s}\x00{d}", .{ cb.path, cb.line });
            try self.cov_br_index.put(key, @intCast(i));
        }
        try w.print("/* ---- coverage (M3-4): {d} Z functions ---- */\n", .{n});
        try w.print("static uint32_t z_cov_counts[{d}];\n", .{n});
        try w.writeAll("static const struct { const char *name; const char *file; int line; } z_cov_functions[] = {\n");
        for (self.cov_fns.items) |f| {
            const cname_lit = try self.cStringLiteral(f.c_name);
            const path_lit = try self.cStringLiteral(f.module_path);
            try w.print("  {{ {s}, {s}, {d} }},\n", .{ cname_lit, path_lit, f.decl.span.line });
        }
        try w.writeAll("};\n");
        // M3-6 line counters/table (file,line), stable sorted.
        try w.print("static uint32_t z_cov_lines[{d}];\n", .{nl});
        try w.writeAll("static const struct { const char *file; int line; } z_cov_lines_table[] = {\n");
        for (self.cov_lines.items) |cl| {
            const path_lit = try self.cStringLiteral(cl.path);
            try w.print("  {{ {s}, {d} }},\n", .{ path_lit, cl.line });
        }
        try w.writeAll("};\n");
        // M3-7 branch truth/total counters + table.
        try w.print("static uint32_t z_cov_br_true[{d}];\n", .{nb});
        try w.print("static uint32_t z_cov_br_total[{d}];\n", .{nb});
        try w.writeAll("static const struct { const char *file; int line; } z_cov_br_table[] = {\n");
        for (self.cov_brs.items) |cb| {
            const path_lit = try self.cStringLiteral(cb.path);
            try w.print("  {{ {s}, {d} }},\n", .{ path_lit, cb.line });
        }
        try w.writeAll("};\n");
        try w.writeAll("static void z_cov_dump(void) {\n");
        try w.writeAll("  const char *z_cp = getenv(\"Z_COVERAGE_FILE\");\n");
        try w.writeAll("  if (z_cp == 0 || *z_cp == 0) z_cp = \"z-cov.txt\";\n");
        try w.writeAll("  FILE *z_cf = fopen(z_cp, \"a\");\n");
        try w.writeAll("  if (z_cf == 0) return;\n");
        try w.print("  for (size_t z_i = 0; z_i < {d}; z_i++) {{\n", .{n});
        try w.writeAll("    fprintf(z_cf, \"%s\\t%u\\t%s\\t%d\\n\", z_cov_functions[z_i].name, z_cov_counts[z_i], z_cov_functions[z_i].file, z_cov_functions[z_i].line);\n");
        try w.writeAll("  }\n");
        try w.print("  for (size_t z_i = 0; z_i < {d}; z_i++) {{\n", .{nl});
        try w.writeAll("    fprintf(z_cf, \"@L\\t%s\\t%d\\t%u\\n\", z_cov_lines_table[z_i].file, z_cov_lines_table[z_i].line, z_cov_lines[z_i]);\n");
        try w.writeAll("  }\n");
        try w.print("  for (size_t z_i = 0; z_i < {d}; z_i++) {{\n", .{nb});
        try w.writeAll("    fprintf(z_cf, \"@B\\t%s\\t%d\\t%u\\n\", z_cov_br_table[z_i].file, z_cov_br_table[z_i].line, z_cov_br_true[z_i]);\n");
        try w.writeAll("    fprintf(z_cf, \"@N\\t%s\\t%d\\t%u\\n\", z_cov_br_table[z_i].file, z_cov_br_table[z_i].line, z_cov_br_total[z_i]);\n");
        try w.writeAll("  }\n");
        try w.writeAll("  fclose(z_cf);\n}\n");
        try self.globals.append(try self.alloc.dupe(u8, g.items));
        self.cov_emitted = true;
    }

    // -- M3-9 §7.4.2.4: module-level reachability pruning -----------------------

    fn reachAddName(self: *Self, names: *std.StringHashMap(void), name: []const u8) !void {
        _ = self;
        if (name.len == 0) return;
        try names.put(name, {});
    }

    fn reachType(self: *Self, tr: *const ast.TypeRef, names: *std.StringHashMap(void), indirect: *bool) anyerror!void {
        switch (tr.*) {
            .named => |n| {
                try self.reachAddName(names, n.name);
                for (n.args) |a| try self.reachType(a, names, indirect);
            },
            .slice, .many_ptr, .optional, .error_union, .inferred_array => |c| try self.reachType(c, names, indirect),
            .ptr, .raw_ptr => |x| try self.reachType(x.child, names, indirect),
            .array => |a| try self.reachType(a.elem, names, indirect),
            .error_set_union => |x| try self.reachType(x.payload, names, indirect),
            .array_param => |x| try self.reachType(x.elem, names, indirect),
            .func => |f| {
                indirect.* = true;
                for (f.params) |a| try self.reachType(a, names, indirect);
                if (f.ret) |r| try self.reachType(r, names, indirect);
            },
            .int_lit => {},
        }
    }

    fn reachExpr(self: *Self, e: *const ast.Expr, names: *std.StringHashMap(void), indirect: *bool, known: *const std.StringHashMap(void)) anyerror!void {
        switch (e.*) {
            .ident => |x| try self.reachAddName(names, x.name),
            .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .null_lit, .self_ref => {},
            .comptime_block => {},
            .field => |x| try self.reachExpr(x.obj, names, indirect, known),
            .index => |x| {
                try self.reachExpr(x.obj, names, indirect, known);
                try self.reachExpr(x.index, names, indirect, known);
            },
            .slice_expr => |x| {
                try self.reachExpr(x.obj, names, indirect, known);
                if (x.start) |v| try self.reachExpr(v, names, indirect, known);
                if (x.end) |v| try self.reachExpr(v, names, indirect, known);
            },
            .call => |x| {
                if (x.callee.* == .ident and !known.contains(x.callee.ident.name)) indirect.* = true;
                try self.reachExpr(x.callee, names, indirect, known);
                for (x.args) |a| try self.reachExpr(a, names, indirect, known);
            },
            .unary => |x| try self.reachExpr(x.operand, names, indirect, known),
            .binary => |x| {
                try self.reachExpr(x.lhs, names, indirect, known);
                try self.reachExpr(x.rhs, names, indirect, known);
            },
            .struct_init => |x| {
                for (x.type_args) |ta| try self.reachType(ta, names, indirect);
                for (x.fields) |f| try self.reachExpr(f.value, names, indirect, known);
            },
            .array_lit => |x| {
                if (x.ty) |t| try self.reachType(t, names, indirect);
                for (x.elems) |el| try self.reachExpr(el, names, indirect, known);
            },
            .enum_lit => |x| if (x.payload) |pl| try self.reachExpr(pl, names, indirect, known),
            .cast => |x| {
                try self.reachType(x.ty, names, indirect);
                try self.reachExpr(x.operand, names, indirect, known);
            },
            .try_expr => |x| try self.reachExpr(x.operand, names, indirect, known),
            .try_block => |x| try self.reachBlock(x.block, names, indirect, known),
            .catch_expr => |x| {
                try self.reachExpr(x.operand, names, indirect, known);
                try self.reachExpr(x.handler, names, indirect, known);
            },
            .orelse_expr => |x| {
                try self.reachExpr(x.operand, names, indirect, known);
                try self.reachExpr(x.fallback, names, indirect, known);
            },
            .unwrap => |x| try self.reachExpr(x.operand, names, indirect, known),
            .builtin => |x| {
                if (x.type_arg) |t| try self.reachType(t, names, indirect);
                for (x.args) |a| try self.reachExpr(a, names, indirect, known);
            },
            .if_expr => |x| {
                for (x.branches) |br| {
                    try self.reachExpr(br.cond, names, indirect, known);
                    try self.reachBlock(br.then, names, indirect, known);
                }
                if (x.else_block) |eb| try self.reachBlock(eb, names, indirect, known);
            },
            .match_expr => |x| {
                try self.reachExpr(x.subject, names, indirect, known);
                for (x.arms) |arm| try self.reachBlock(arm.body, names, indirect, known);
            },
            .block => |b| try self.reachBlock(b, names, indirect, known),
            .unsafe_block => |x| try self.reachBlock(x.block, names, indirect, known),
            .scope_block => |x| try self.reachBlock(x.body, names, indirect, known),
        }
    }

    fn reachStmt(self: *Self, st: *const ast.Stmt, names: *std.StringHashMap(void), indirect: *bool, known: *const std.StringHashMap(void)) anyerror!void {
        switch (st.*) {
            .let_decl => |x| {
                if (x.ty) |t| try self.reachType(t, names, indirect);
                if (x.init) |i| try self.reachExpr(i, names, indirect, known);
            },
            .expr_stmt => |x| try self.reachExpr(x.expr, names, indirect, known),
            .assign => |x| {
                try self.reachExpr(x.target, names, indirect, known);
                try self.reachExpr(x.value, names, indirect, known);
            },
            .return_stmt => |x| if (x.value) |v| try self.reachExpr(v, names, indirect, known),
            .break_stmt, .continue_stmt => {},
            .defer_stmt => |x| try self.reachStmt(x.body, names, indirect, known),
            .while_stmt => |x| {
                try self.reachExpr(x.cond, names, indirect, known);
                try self.reachBlock(x.body, names, indirect, known);
            },
            .for_stmt => |x| {
                try self.reachExpr(x.iter, names, indirect, known);
                try self.reachBlock(x.body, names, indirect, known);
            },
            .block_stmt => |x| try self.reachBlock(x.block, names, indirect, known),
            .spawn_stmt => |x| try self.reachExpr(x.callee, names, indirect, known),
        }
    }

    fn reachBlock(self: *Self, b: *const ast.Block, names: *std.StringHashMap(void), indirect: *bool, known: *const std.StringHashMap(void)) anyerror!void {
        for (b.stmts) |st| try self.reachStmt(st, names, indirect, known);
        if (b.tail) |t| try self.reachExpr(t, names, indirect, known);
    }

    fn reachFnDecl(self: *Self, fd: *const ast.FnDecl, names: *std.StringHashMap(void), indirect: *bool, known: *const std.StringHashMap(void)) anyerror!void {
        for (fd.params) |p| try self.reachType(p.ty, names, indirect);
        if (fd.ret) |t| try self.reachType(t, names, indirect);
        if (fd.body) |b| try self.reachBlock(b, names, indirect, known);
    }

    fn reachItem(self: *Self, item: ast.Item, names: *std.StringHashMap(void), indirect: *bool, known: *const std.StringHashMap(void)) anyerror!void {
        switch (item) {
            .fn_decl => |fd| try self.reachFnDecl(fd, names, indirect, known),
            .struct_decl => |sd| {
                for (sd.fields) |f| try self.reachType(f.ty, names, indirect);
                for (sd.methods) |md| try self.reachFnDecl(md, names, indirect, known);
            },
            .enum_decl => |ed| for (ed.variants) |v| if (v.payload) |p| try self.reachType(p, names, indirect),
            .interface_decl => |id| for (id.methods) |md| try self.reachFnDecl(md, names, indirect, known),
            .impl_decl => |impl| {
                for (impl.interface_args) |t| try self.reachType(t, names, indirect);
                for (impl.target_args) |t| try self.reachType(t, names, indirect);
                for (impl.methods) |md| try self.reachFnDecl(md, names, indirect, known);
            },
            .const_decl => |cd| {
                if (cd.ty) |t| try self.reachType(t, names, indirect);
                try self.reachExpr(cd.value, names, indirect, known);
            },
            .error_set_decl => {},
        }
    }

    fn moduleDeclHasName(self: *Self, mi: usize, name: []const u8) bool {
        for (self.opts.modules[mi].file.items) |item| switch (item) {
            .fn_decl => |fd| if (std.mem.eql(u8, fd.name, name)) return true,
            .struct_decl => |sd| if (std.mem.eql(u8, sd.name, name)) return true,
            .enum_decl => |ed| if (std.mem.eql(u8, ed.name, name)) return true,
            .interface_decl => |id| if (std.mem.eql(u8, id.name, name)) return true,
            .const_decl => |cd| if (std.mem.eql(u8, cd.name, name)) return true,
            .error_set_decl => |ed| if (std.mem.eql(u8, ed.name, name)) return true,
            else => {},
        };
        return false;
    }

    fn moduleIndexOfName(self: *Self, name: []const u8) ?usize {
        for (self.opts.modules, 0..) |_, mi| if (self.moduleDeclHasName(mi, name)) return mi;
        return null;
    }

    fn computeReachability(self: *Self) !void {
        const n = self.opts.modules.len;
        const reach = try self.alloc.alloc(bool, n);
        @memset(reach, false);
        reach[0] = true;
        var known = std.StringHashMap(void).init(self.alloc);
        // Known declaration names (for indirect-call conservatism).
        for (self.opts.modules, 0..) |m, mi| {
            _ = mi;
            for (m.file.items) |item| switch (item) {
                .fn_decl => |fd| known.put(fd.name, {}) catch {},
                .struct_decl => |sd| known.put(sd.name, {}) catch {},
                .enum_decl => |ed| known.put(ed.name, {}) catch {},
                .interface_decl => |id| known.put(id.name, {}) catch {},
                .const_decl => |cd| known.put(cd.name, {}) catch {},
                .error_set_decl => |ed| known.put(ed.name, {}) catch {},
                else => {},
            };
        }
        var indirect = false;
        var queue = std.ArrayList(usize).init(self.alloc);
        try queue.append(0);
        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            const mi = queue.items[qi];
            var names = std.StringHashMap(void).init(self.alloc);
            for (self.opts.modules[mi].file.items) |item| try self.reachItem(item, &names, &indirect, &known);
            var it = names.iterator();
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                // Import alias -> target module.
                for (self.opts.modules[mi].file.imports) |imp| {
                    const last = if (std.mem.lastIndexOfScalar(u8, imp.module, '.')) |dot| imp.module[dot + 1 ..] else imp.module;
                    const alias = imp.alias orelse last;
                    if (std.mem.eql(u8, alias, name) or std.mem.eql(u8, imp.module, name) or std.mem.eql(u8, last, name)) {
                        const target = self.moduleIndexByName(imp.module);
                        if (target) |ti| if (!reach[ti]) {
                            reach[ti] = true;
                            try queue.append(ti);
                        };
                    }
                }
                // Declaration name -> declaring module(s), conservative on dup.
                for (self.opts.modules, 0..) |_, di| {
                    if (reach[di]) continue;
                    if (self.moduleDeclHasName(di, name)) {
                        reach[di] = true;
                        try queue.append(di);
                    }
                }
            }
        }
        if (indirect) {
            // Cannot prove targets of function values / unknown callees.
            @memset(reach, true);
            if (self.stats) |st| st.reach_conservative = true;
        }
        self.reachable_modules = reach;
        var kept: u64 = 0;
        var pruned: u64 = 0;
        for (reach) |r| {
            if (r) kept += 1 else pruned += 1;
        }
        if (self.stats) |st| {
            st.reach_kept = kept;
            st.reach_pruned = pruned;
        }
    }

    fn moduleIndexByName(self: *Self, name: []const u8) ?usize {
        for (self.opts.modules, 0..) |m, mi| if (std.mem.eql(u8, m.name, name)) return mi;
        return null;
    }

    fn moduleKept(self: *Self, mi: usize) bool {
        if (self.reachable_modules.len == 0) return true;
        return self.reachable_modules[mi];
    }

    fn nameBeforeTypeArgs(name: []const u8) []const u8 {
        var end: usize = 0;
        while (end < name.len and name[end] != '$') end += 1;
        return name[0..end];
    }

    fn instBaseKept(self: *Self, name: []const u8) bool {
        var base = name;
        if (std.mem.indexOfScalar(u8, base, '.')) |dot| base = base[0..dot];
        base = nameBeforeTypeArgs(base);
        if (base.len == 0) return true;
        var found = false;
        for (self.opts.modules, 0..) |m, mi| {
            for (m.file.items) |item| switch (item) {
                .struct_decl => |sd| if (std.mem.eql(u8, sd.name, base)) {
                    found = true;
                    if (self.moduleKept(mi)) return true;
                },
                .enum_decl => |ed| if (std.mem.eql(u8, ed.name, base)) {
                    found = true;
                    if (self.moduleKept(mi)) return true;
                },
                else => {},
            };
        }
        return !found;
    }

    fn instKept(self: *Self, inst: *const types.Instantiation) bool {
        var base = inst.base_name;
        if (std.mem.indexOfScalar(u8, base, '.')) |dot| base = base[0..dot];
        const simple = nameBeforeTypeArgs(base);
        if (simple.len == 0) return true;
        for (self.opts.modules, 0..) |m, mi| {
            for (m.file.items) |item| switch (item) {
                .fn_decl => |fd| if (std.mem.eql(u8, fd.name, simple) and inst.kind == .func) return self.moduleKept(mi),
                .struct_decl => |sd| if (std.mem.eql(u8, sd.name, simple)) return self.moduleKept(mi),
                else => {},
            };
        }
        // Generic method/instance whose base declaration could not be resolved:
        // keep it (cannot prove unreachable).
        return true;
    }

    fn genAll(self: *Self) !void {
        try self.computeReachability();
        // Enums/aggregates first so #line directives and type units are ordered.
        // RFC-0005: generic base declarations never emit C; instances do.
        for (self.opts.modules, 0..) |m, mi| {
            if (!self.moduleKept(mi)) continue;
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
        // RFC-0006: dyn typedefs/vtable types/instances, only for dyn_interfaces.
        try self.prepareDyn();
        for (self.opts.modules, 0..) |m, mi| {
            if (!self.moduleKept(mi)) continue;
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
                    if (impl.target_args.len != 0) continue; // generic instance impls: via Program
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
                if (!self.instKept(inst)) continue;
                if (self.inst_emitted.contains(inst.mangled)) continue;
                const info = try self.makeInstFn(inst);
                try self.inst_emitted.put(try self.alloc.dupe(u8, inst.mangled), {});
                try self.genProto(info);
                try inst_ready.append(info);
            }
        }
        for (self.inst_agg_order.items) |agg| {
            if (!self.instBaseKept(agg.name)) continue;
            for (agg.method_order) |info| try self.genProto(info);
        }
        if (self.opts.coverage) try self.emitCoverageDecls();
        // Bodies, in declaration order.
        for (self.opts.modules, 0..) |m, mi| {
            if (!self.moduleKept(mi)) continue;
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
                    if (impl.target_args.len != 0) continue; // generic instance impls: via Program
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
            if (!self.instBaseKept(agg.name)) continue;
            for (agg.method_order) |info| {
                if (info.decl.body != null) try self.genFnBody(info);
            }
        }
        try self.emitDynArtifacts();
    }

    fn genProto(self: *Self, f: *FnInfo) !void {
        if (f.c_name.len == 0) return;
        if (self.opts.coverage and !f.is_extern and f.decl.body != null and !self.cov_index.contains(f.c_name)) {
            try self.cov_fns.append(f);
            try self.cov_index.put(f.c_name, 0);
        }
        const params = try self.cParamList(f);
        const sig = try self.cFnSignature(f.ret, f.c_name, params);
        const text = if (f.is_extern)
            try self.fmt("extern {s};", .{sig})
        else
            try self.fmt("{s};", .{sig});
        try self.protos.append(text);
    }

    fn cParamList(self: *Self, f: *FnInfo) ![]const u8 {
        if (f.params.len == 0) return "void";
        var out = Buf.init(self.alloc);
        for (f.params, 0..) |p, i| {
            if (i != 0) try out.appendSlice(", ");
            try out.writer().print("{s}", .{try self.cDeclarator(p.ty, p.cname)});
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
        // M3-22: comptime array const -> raw C array with brace initializer.
        if (cd.value.* == .comptime_block and self.program != null) {
            if (self.program.?.comptime_values.get(cd.value)) |cv| {
                if (cv.array_items) |items| {
                    if (ty != .array) {
                        return self.cgErr("E0901", cd.span, "codegen: comptime const array requires array type", .{});
                    }
                    const arr = ty.array;
                    if (items.len != arr.len) {
                        return self.cgErr("E0901", cd.span, "codegen: comptime array length mismatch (type {d}, items {d})", .{ arr.len, items.len });
                    }
                    const elem_c = try self.cType(arr.elem.*);
                    const braces = try self.comptimeArrayBraces(items);
                    const line_text = try self.fmt("static const {s} {s}[{d}] = {s};", .{ elem_c, info.c_name, arr.len, braces });
                    try self.globals.append(line_text);
                    try self.raw_const.put(info.c_name, {});
                    return;
                }
            }
        }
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
        try self.output.appendSlice("#include <stdint.h>\n#include <stddef.h>\n#include <stdbool.h>\n#include <stdlib.h>\n#include <stdio.h>\n#include <string.h>\n\n");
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
        try self.line(buf, "{s} = {{0}};", .{try self.cDeclarator(ty, name)});
        return name;
    }

    /// Apply the implicit `T` -> `?T` promotion (§9.2) where a typed
    /// destination expects an optional. Never wraps unknown/optional values.
    /// Ty for a named function value (raw C function as `fn (...)`). Methods are
    /// not first-class in M2 (E0901 at use sites).
    fn fnValueTy(self: *Self, f: *FnInfo) !Ty {
        var params = std.ArrayList(Ty).init(self.alloc);
        for (f.params) |p| {
            if (p.is_self) continue;
            try params.append(p.ty);
        }
        return Ty{ .func = .{ .params = params.items, .ret = try self.mk(f.ret) } };
    }

    fn coerce(self: *Self, v: Val, target: Ty) !Val {
        // RFC-0011: function pointers are values; require an identical signature
        // (C ABI must match exactly, e.g. extern callbacks).
        if (isFuncTy(target)) {
            if (!isFuncTy(v.ty)) {
                return self.cgErr("E0901", .{}, "codegen: expected a function pointer value, found a non-function value", .{});
            }
            if (!tyEql(v.ty, target)) {
                return self.cgErr("E0901", .{}, "codegen: function pointer signature is not C-ABI compatible (RFC-0011 §extern callbacks)", .{});
            }
            return v;
        }
        // RFC-0006: `&T`/`&mut T` -> `dyn Interface` fat pointer coercion.
        if (self.dynIfaceOfTy(target)) |iface| return self.coerceToDyn(v, iface);
        switch (target) {
            .optional => |inner| {
                switch (v.ty) {
                    .optional, .null_ty, .unknown => return v,
                    else => {},
                }
                // The payload may itself need coercion (e.g. `?dyn Shape = &p`).
                const cv = try self.coerce(v, inner.*);
                const rc = try self.cType(target);
                return .{
                    .text = try self.fmt("({s}){{ .has = true, .val = {s} }}", .{ rc, cv.text }),
                    .ty = target,
                };
            },
            else => return v,
        }
    }

    fn coerceToDyn(self: *Self, v: Val, iface: []const u8) !Val {
        if (self.dynIfaceOfTy(v.ty)) |existing| {
            if (std.mem.eql(u8, existing, iface)) return v;
            return self.cgErr("E0901", .{}, "codegen: cannot convert `dyn {s}` to `dyn {s}`", .{ existing, iface });
        }
        const child: ?Ty = switch (v.ty) {
            .ptr => |p| p.child.*,
            .raw_ptr => |p| p.child.*,
            else => null,
        };
        const ct = child orelse
            return self.cgErr("E0901", .{}, "codegen: `dyn {s}` requires a borrow (`&value`, E0705 from the checker)", .{iface});
        const tname = switch (ct) {
            .named => |n| try self.lastPathComponent(n),
            else => return self.cgErr("E0901", .{}, "codegen: `dyn {s}` source must be a borrowed concrete type", .{iface}),
        };
        const p = self.program orelse
            return self.cgErr("E0901", .{}, "codegen: `dyn` lowering needs checker metadata (impls)", .{});
        if (!p.implements(iface, tname)) {
            return self.cgErr("E0901", .{}, "codegen: type '{s}' does not implement '{s}' (E0705 from the checker)", .{ tname, iface });
        }
        const key = try self.fmt("{s}\x00{s}", .{ iface, tname });
        const vt = self.dyn_vt_names.get(key) orelse
            return self.cgErr("E0901", .{}, "codegen: no vtable was generated for `impl {s} for {s}`", .{ iface, tname });
        if (!self.dyn_vt_used.contains(vt)) {
            try self.dyn_vt_used.put(try self.alloc.dupe(u8, vt), {});
            // Forward-declare the object now so this body may reference it; the
            // definition is emitted by emitDynArtifacts at the end.
            for (self.dyn_vts.items) |cand| {
                if (std.mem.eql(u8, cand.vt_c, vt)) {
                    try self.protos.append(try self.fmt("static const {s} {s};", .{ cand.vt_type_c, cand.vt_c }));
                    break;
                }
            }
        }
        const dyn_c = try self.ensureDyn(iface);
        return .{
            .text = try self.fmt("({s}){{ .ptr = (void*)({s}), .vt = &{s} }}", .{ dyn_c, v.text, vt }),
            .ty = Ty{ .named = try self.fmt("dyn {s}", .{iface}) },
        };
    }

    // -- §8.4.3.2: compile-time folding -------------------------------------

    fn intTyRange(ty: Ty) ?struct { min: i128, max: i128 } {
        return switch (ty) {
            .int => |i| blk: {
                if (i.bits >= 64) {
                    if (i.signed) break :blk .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) };
                    break :blk .{ .min = 0, .max = std.math.maxInt(u64) };
                }
                const bits: u7 = @intCast(i.bits);
                if (i.signed) {
                    const half: i128 = @as(i128, 1) << (bits - 1);
                    break :blk .{ .min = -half, .max = half - 1 };
                }
                break :blk .{ .min = 0, .max = (@as(i128, 1) << bits) - 1 };
            },
            .char_ => .{ .min = 0, .max = 255 },
            else => null,
        };
    }

    fn intFits(ty: Ty, v: i128) bool {
        const r = intTyRange(ty) orelse return false;
        return v >= r.min and v <= r.max;
    }

    fn foldedIntText(self: *Self, ty: Ty, v: i128) ![]const u8 {
        switch (ty) {
            .int => |i| {
                if (i.signed) return self.fmt("{d}", .{@as(i64, @intCast(v))});
                return self.fmt("{d}", .{@as(u64, @intCast(v))});
            },
            .char_ => return self.fmt("{d}", .{@as(u8, @intCast(v))}),
            else => return self.fmt("{d}", .{@as(i64, @intCast(v))}),
        }
    }

    /// Try to fold an integer arithmetic/comparison operation. Returns null when
    /// the operation must stay a runtime checked helper (overflow, div-by-zero,
    /// unknown operand, non-integer type).
    fn tryFoldBinary(self: *Self, op: ast.BinaryOp, lv: Val, rv: Val) !?Val {
        const a = lv.known orelse return null;
        const b = rv.known orelse return null;
        const lty_int = isIntLike(lv.ty);
        if (!lty_int and !isIntLike(rv.ty)) return null;
        const int_ty: Ty = unifyIntTy(lv.ty, rv.ty) orelse (if (isIntLike(lv.ty)) lv.ty else rv.ty);
        // Comparisons fold to bool without touching checked arithmetic.
        switch (op) {
            .eq, .ne, .lt, .le, .gt, .ge => {
                const o: i128 = switch (op) {
                    .eq => if (a == b) @as(i128, 1) else 0,
                    .ne => if (a != b) @as(i128, 1) else 0,
                    .lt => if (a < b) @as(i128, 1) else 0,
                    .le => if (a <= b) @as(i128, 1) else 0,
                    .gt => if (a > b) @as(i128, 1) else 0,
                    .ge => if (a >= b) @as(i128, 1) else 0,
                    else => unreachable,
                };
                return .{ .text = if (o != 0) "true" else "false", .ty = Ty.bool_, .known = o };
            },
            else => {},
        }
        var result: i128 = 0;
        switch (op) {
            .add => {
                const ov = @addWithOverflow(a, b);
                if (ov[1] != 0) return null;
                result = ov[0];
            },
            .sub => {
                const ov = @subWithOverflow(a, b);
                if (ov[1] != 0) return null;
                result = ov[0];
            },
            .mul => {
                const ov = @mulWithOverflow(a, b);
                if (ov[1] != 0) return null;
                result = ov[0];
            },
            .div => {
                if (b == 0) return null;
                if (a == std.math.minInt(i64) and b == -1) return null;
                result = @divTrunc(a, b);
            },
            .mod => {
                if (b == 0) return null;
                if (a == std.math.minInt(i64) and b == -1) return null;
                result = @rem(a, b);
            },
            .bit_and => result = a & b,
            .bit_or => result = a | b,
            .bit_xor => result = a ^ b,
            .shl, .shr => {
                if (!isIntLike(int_ty)) return null;
                const bits: i128 = switch (int_ty) {
                    .int => |i| i.bits,
                    .char_ => 8,
                    else => return null,
                };
                if (b < 0 or b >= bits) return null;
                const sh: u7 = @intCast(b);
                if (op == .shl) {
                    const ov = @shlWithOverflow(a, sh);
                    if (ov[1] != 0) return null;
                    result = ov[0];
                } else {
                    result = a >> sh;
                }
            },
            else => return null,
        }
        if (!intFits(int_ty, result)) return null;
        // The checked-arith helper is not emitted: count it as eliminated.
        switch (op) {
            .add, .sub, .mul, .div, .mod, .shl, .shr => self.countElimConst(),
            else => {},
        }
        return .{ .text = try self.foldedIntText(int_ty, result), .ty = int_ty, .known = result, .rmin = result, .rmax = result, .range_stable = true };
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

    fn comptimeArrayBraces(self: *Self, items: []const i128) ![]const u8 {
        var b = Buf.init(self.alloc);
        const w = b.writer();
        try w.writeAll("{");
        for (items, 0..) |it, i| {
            if (i != 0) try w.writeAll(", ");
            if (it < 0) {
                try w.print("({d})", .{it});
            } else {
                try w.print("{d}", .{it});
            }
        }
        try w.writeAll("}");
        return b.items;
    }

    fn comptimeExpr(self: *Self, e: *const ast.Expr, expect: ?Ty) !Val {
        const p = self.program orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: comptime value missing (checker must evaluate before codegen)", .{});
        const cv = p.comptime_values.get(e) orelse
            return self.cgErr("E0901", ast.exprSpan(e), "codegen: comptime value missing (checker must evaluate before codegen)", .{});
        var ty: Ty = expect orelse Ty{ .int = .{ .bits = 64, .signed = true } };
        if (p.expr_types.get(e)) |tid| ty = try self.tyFromTypeId(tid);
        if (cv.array_items) |items| {
            if (ty != .array) {
                return self.cgErr("E0901", ast.exprSpan(e), "codegen: comptime array requires an array type", .{});
            }
            const arr = ty.array;
            if (items.len != arr.len) {
                return self.cgErr("E0901", ast.exprSpan(e), "codegen: comptime array length mismatch (type {d}, items {d})", .{ arr.len, items.len });
            }
            const braces = try self.comptimeArrayBraces(items);
            const raw_init = self.raw_array_init;
            self.raw_array_init = false;
            if (raw_init) {
                const elem_c = try self.cType(arr.elem.*);
                return .{ .text = try self.fmt("({s}[{d}]){s}", .{ elem_c, arr.len, braces }), .ty = ty };
            }
            const tc = try self.cType(ty);
            return .{ .text = try self.fmt("({s}){{ .d = {s} }}", .{ tc, braces }), .ty = ty };
        }
        if (cv.str_value) |sv| {
            // M3-36: comptime string result (@typeName/@fieldName/@variantName) —
            // emit as a zstr string literal (escaped).
            var v = try self.strVal(sv);
            v.known_len = sv.len;
            v.ty = Ty.str;
            return v;
        }
        if (ty == .bool_ or cv.is_bool) {
            return .{ .text = if (cv.bool_value) "true" else "false", .ty = Ty.bool_, .known = if (cv.bool_value) @as(i128, 1) else 0 };
        }
        const text = if (cv.int_value < 0)
            try self.fmt("({d})", .{cv.int_value})
        else
            try self.fmt("{d}", .{cv.int_value});
        return .{ .text = text, .ty = ty, .known = cv.int_value };
    }

    fn expr(self: *Self, buf: *Buf, e: *const ast.Expr, expect: ?Ty) anyerror!Val {
        switch (e.*) {
            .int_lit => |x| return self.intLit(x.text, x.span, expect),
            .comptime_block => return self.comptimeExpr(e, expect),
            .float_lit => |x| {
                const cleaned = try self.stripUnderscores(x.text);
                const fty: Ty = if (expect) |t| (if (isFloatLike(t)) t else Ty{ .float = 64 }) else Ty{ .float = 64 };
                return .{ .text = cleaned, .ty = fty };
            },
            .string_lit => |x| {
                var v = try self.strVal(x.text);
                v.known_len = x.text.len;
                v.rmin = byteMin(x.text);
                v.rmax = byteMax(x.text);
                return v;
            },
            .char_lit => |x| return .{ .text = try self.fmt("((char){d})", .{x.value}), .ty = Ty.char_, .known = @intCast(x.value), .rmin = @intCast(x.value), .rmax = @intCast(x.value), .range_stable = true },
            .bool_lit => |x| return .{ .text = if (x.value) "true" else "false", .ty = Ty.bool_, .known = if (x.value) @as(i128, 1) else 0 },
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
                if (self.lookupLocal(x.name)) |loc| {
                    var v = Val{ .text = loc.cname, .ty = loc.ty, .lvalue = loc.mutable, .field_ranges = loc.field_ranges, .stable = true, .raw_array = loc.raw_array, .err_payload = loc.err_payload, .owner_flag = loc.owner_flag };
                    v.rmin = loc.rmin;
                    v.rmax = loc.rmax;
                    v.range_stable = loc.invariant_ranges or (!loc.mutable and loc.field_ranges == null);
                    if (self.inductionRange(x.name)) |r| {
                        v.rmin = r[0];
                        v.rmax = r[1];
                        v.range_stable = true;
                    }
                    return v;
                }
                if (std.mem.startsWith(u8, x.name, "error.")) {
                    const ename = x.name["error.".len..];
                    const code = try self.errorCodeOf(ename);
                    return .{ .text = try self.fmt("{d}u", .{code}), .ty = Ty.error_code };
                }
                if (self.resolveConst(self.cur_module, x.name)) |c| {
                    const ty = c.ty orelse try self.inferExprTy(c.decl.value, null);
                    var v = Val{ .text = c.c_name, .ty = ty, .stable = true, .raw_array = self.raw_const.contains(c.c_name) };
                    switch (c.decl.value.*) {
                        .int_lit => if (self.constIntValue(c.decl.value)) |iv| {
                            v.rmin = iv;
                            v.rmax = iv;
                            v.known = iv;
                            v.range_stable = true;
                        },
                        .string_lit => |lit| {
                            v.known_len = lit.text.len;
                            v.rmin = byteMin(lit.text);
                            v.rmax = byteMax(lit.text);
                            v.range_stable = true;
                        },
                        else => {},
                    }
                    return v;
                }
                // RFC-0011: a named function used as a value decays to a C
                // function pointer (`&z_named` / function name).
                if (self.resolveFn(self.cur_module, x.name)) |f| {
                    if (f.is_method) {
                        return self.cgErr("E0901", x.span, "codegen: methods are not first-class values in M2 (`{s}`)", .{x.name});
                    }
                    if (f.decl.generics.len != 0) {
                        return self.cgErr("E0901", x.span, "codegen: generic function '{s}' needs a monomorphized instance before use as a value", .{x.name});
                    }
                    return .{ .text = f.c_name, .ty = try self.fnValueTy(f) };
                }
                return self.cgErr("E0901", x.span, "codegen: unresolved identifier '{s}'", .{x.name});
            },
            .self_ref => |x| {
                if (self.lookupLocal("self")) |loc| return .{ .text = loc.cname, .ty = loc.ty, .lvalue = true, .stable = true };
                return self.cgErr("E0901", x.span, "codegen: `self` outside a method", .{});
            },
            .field => |x| return self.fieldExpr(buf, e, x.obj, x.name),
            .index => |x| return self.indexExpr(buf, e, x.obj, x.index),
            .slice_expr => |x| return self.sliceExpr(buf, e, x.obj, x.start, x.end),
            .call => |x| {
                if (x.callee.* == .ident and std.mem.startsWith(u8, x.callee.ident.name, "error.") and x.args.len == 1) {
                    return self.errorPayloadLit(buf, x.callee.ident.name["error.".len..], x.args[0]);
                }
                return self.trackOwnedTemporary(buf, try self.callExpr(buf, e, x.callee, x.args));
            },
            .unary => |x| return self.unaryExpr(buf, x.op, x.operand, expect),
            .binary => |x| return self.binaryExpr(buf, e, x.op, x.lhs, x.rhs, expect),
            .struct_init => |x| return self.structInit(buf, e, expect, x.type_name, x.fields),
            .array_lit => |x| return self.arrayLit(buf, e, x.ty, x.elems),
            .enum_lit => |x| return self.enumLit(buf, e, x.name, x.payload, expect),
            .cast => |x| {
                const ty = try self.tyFromRef(x.ty);
                const v = try self.expr(buf, x.operand, ty);
                if (isIntLike(ty)) {
                    if (v.known) |kv| {
                        if (intFits(ty, kv)) {
                            return .{ .text = try self.foldedIntText(ty, kv), .ty = ty, .known = kv };
                        }
                    }
                }
                // RFC-0011 +協作裁決: fn value <-> raw pointer casts (unsafe gated
                // by the checker). Use an explicit uintptr_t intermediate so clang
                // -Wall -Wextra -Werror stays clean.
                const fn_to_ptr = isFuncTy(v.ty) and (isPtrLike(ty) or isIntLike(ty));
                const ptr_to_fn = isFuncTy(ty) and (isPtrLike(v.ty) or isIntLike(v.ty));
                if (fn_to_ptr or ptr_to_fn) {
                    return .{
                        .text = try self.fmt("(({s})(uintptr_t)({s}))", .{ try self.cType(ty), v.text }),
                        .ty = ty,
                    };
                }
                const tc = try self.cType(ty);
                var cv = Val{ .text = try self.fmt("(({s})({s}))", .{ tc, v.text }), .ty = ty };
                if (isIntLike(ty)) {
                    if (v.rmin != null and v.rmax != null) {
                        if (intTyRange(ty)) |r| {
                            cv.rmin = @max(v.rmin.?, r.min);
                            cv.rmax = @min(v.rmax.?, r.max);
                            cv.range_stable = v.range_stable;
                            if (cv.rmin.? > cv.rmax.?) {
                                cv.rmin = null;
                                cv.rmax = null;
                            }
                        }
                    }
                }
                return cv;
            },
            .try_expr => |x| return self.tryExpr(buf, e, x.operand),
            .try_block => |x| return self.tryBlock(buf, x.block),
            .catch_expr => |x| return self.catchExpr(buf, e, x.operand, x.binding, x.handler, expect),
            .orelse_expr => |x| return self.orelseExpr(buf, e, x.operand, x.fallback, expect),
            .unwrap => |x| return self.unwrapExpr(buf, e, x.operand),
            .builtin => |x| return self.maybeAutoTry(buf, try self.builtinExpr(buf, x.name, x.args, x.type_arg, x.span, expect)),
            .if_expr => |x| return self.ifExpr(buf, x, expect),
            .match_expr => |x| return self.matchExpr(buf, x, expect),
            .block => |x| return self.blockValue(buf, x, expect, false),
            .unsafe_block => |x| return self.blockValue(buf, x.block, expect, false),
            .scope_block => |x| {
                // RFC-0009: scope is a void statement-expression.
                try self.scopeBlock(buf, x);
                return .{ .text = "((void)0)", .ty = Ty.void };
            },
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
            return .{
                .text = try self.fmt("{d}ull", .{value}),
                .ty = Ty{ .int = .{ .bits = 64, .signed = false } },
                .known = @intCast(value),
                .rmin = @intCast(value),
                .rmax = @intCast(value),
                .range_stable = true,
            };
        }
        return .{
            .text = try self.fmt("{d}", .{value}),
            .ty = ty,
            .known = @intCast(value),
            .rmin = @intCast(value),
            .rmax = @intCast(value),
            .range_stable = true,
        };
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
        // RFC-0015 LICM-lite: when `@len/base.len` was hoisted for this base,
        // use the cached temp for the `.len` field too — including `&T` bases,
        // whose C access is `base->len` (pointer member access).
        if (std.mem.eql(u8, name, "len")) {
            if (self.lenHoistFor(objv.text)) |temp| {
                return .{ .text = temp, .ty = usizeTy(), .known_len = objv.known_len };
            }
        }
        const obj_ty = objv.ty;
        switch (obj_ty) {
            .str, .slice => {
                if (std.mem.eql(u8, name, "len")) {
                    if (self.lenHoistFor(objv.text)) |temp| {
                        return .{ .text = temp, .ty = usizeTy(), .known_len = objv.known_len };
                    }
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
                        // `(*ptr).field` through a pointer receiver is an lvalue and
                        // must stay direct (no copy), notably for array fields:
                        // `self.items[i] = v` must write through the pointer.
                        var fv = Val{
                            .text = try self.fmt("(({s})->{s})", .{ objv.text, try self.cIdent(name) }),
                            .ty = f.ty,
                            .lvalue = true,
                            .stable = objv.stable,
                        };
                        fv.range_stable = objv.range_stable;
                        fv.owner_flag = objv.owner_flag;
                        return fv;
                    }
                }
            }
            const sep2: []const u8 = if (isPtrLike(obj_ty)) "->" else ".";
            return .{ .text = try self.fmt("(({s}){s}{s})", .{ objv.text, sep2, try self.cIdent(name) }), .ty = Ty.unknown, .lvalue = isPtrLike(obj_ty) };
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
        var v = Val{
            .text = try self.fmt("(({s}){s}{s})", .{ objv.text, sep, try self.cIdent(name) }),
            .ty = fld.ty,
            .lvalue = obj_lvalue,
        };
        if (objv.field_ranges) |fm| {
            if (fm.get(name)) |r| {
                v.rmin = r[0];
                v.rmax = r[1];
            }
        }
        v.range_stable = objv.range_stable;
        // Field access on a stable base is still a single-evaluation lvalue.
        v.stable = objv.stable and obj_lvalue;
        v.owner_flag = objv.owner_flag;
        return v;
    }

    /// §8.4.3.3: reuse a bounds check already emitted for the same
    /// (base, index) inside the current basic block.
    fn checkedIndex(self: *Self, buf: *Buf, key: []const u8, index_text: []const u8, len_text: []const u8) ![]const u8 {
        if (self.check_cache.get(key)) |cached| {
            self.countElimDup();
            return cached;
        }
        const t = try self.tmp("z_ck");
        try self.line(buf, "size_t {s} = zrt_check_index((size_t)({s}), {s});", .{ t, index_text, len_text });
        self.countCheck();
        try self.check_cache.put(try self.alloc.dupe(u8, key), t);
        return t;
    }

    fn indexExpr(self: *Self, buf: *Buf, e: *const ast.Expr, obj: *const ast.Expr, idx: *const ast.Expr) !Val {
        const objv = try self.expr(buf, obj, null);
        const idv = try self.expr(buf, idx, usizeTy());
        var v = try self.indexRaw(buf, e, objv, idv, idx);
        // §8.4.3.2: element range flows through indexing for later overflow
        // elimination (`sum += xs[i]`, `m[i][j] + ...`).
        if (objv.rmin) |lo| {
            v.rmin = lo;
            v.rmax = objv.rmax;
            v.range_stable = objv.range_stable;
        } else if (intTyRange(v.ty)) |tr| {
            // Element type bounds are invariant: `TEXT[i]` (u8) is always 0..255.
            v.rmin = tr.min;
            v.rmax = tr.max;
            v.range_stable = true;
        } else {
            // Aggregate element (e.g. `cells[i]`): stability follows the base.
            v.range_stable = objv.range_stable;
        }
        v.field_ranges = objv.field_ranges;
        // A direct element lvalue on a stable base is stable too; this keeps
        // nested array indexing (`m[i][j]`) as direct C subscripts (no temps).
        v.stable = objv.stable and v.lvalue;
        return v;
    }

    fn indexRaw(self: *Self, buf: *Buf, e: *const ast.Expr, objv: Val, idv: Val, idx: *const ast.Expr) !Val {
        switch (objv.ty) {
            .str => {
                const elem_ty = Ty{ .int = .{ .bits = 8, .signed = false } };
                // §8.4.3.1 guard-aware BCE: `if (i < @len(s)) s[i]`.
                if (objv.stable and self.guardIndexSafe(objv.text, idx, objv.known_len)) {
                    self.countElimIter();
                    return .{ .text = try self.fmt("({s}).ptr[{s}]", .{ objv.text, idv.text }), .ty = elem_ty, .lvalue = true };
                }
                const tmpv = try self.tmp("z_s");
                try self.line(buf, "zstr {s} = {s};", .{ tmpv, objv.text });
                // M2-20: proven index range [0, len) removes the check.
                if (objv.known_len) |ln| {
                    if (idv.known == null and idv.rmin != null and idv.rmax != null and idv.range_stable and
                        idv.rmin.? >= 0 and idv.rmax.? < @as(i128, @intCast(ln)))
                    {
                        self.countElimIter();
                        return .{ .text = try self.fmt("({s}).ptr[{s}]", .{ tmpv, idv.text }), .ty = elem_ty, .lvalue = true };
                    }
                }
                // §8.4.3.4: induction variable bounded by this base's length.
                if (self.loopIndexSafe(objv.text, idx, objv.ty, objv.known_len)) {
                    self.countElimIter();
                    return .{
                        .text = try self.fmt("({s}).ptr[{s}]", .{ tmpv, idv.text }),
                        .ty = elem_ty,
                        .lvalue = true,
                    };
                }
                // Constant index into a length-known string: compile-time BCE.
                if (idv.known) |kv| {
                    if (objv.known_len) |ln| {
                        if (kv < 0 or kv >= @as(i128, @intCast(ln))) {
                            return self.cgErr("E0202", ast.exprSpan(e), "constant index {d} out of bounds for string of length {d}", .{ kv, ln });
                        }
                        self.countElimConst();
                        return .{
                            .text = try self.fmt("({s}).ptr[{d}]", .{ tmpv, @as(usize, @intCast(kv)) }),
                            .ty = elem_ty,
                            .lvalue = true,
                        };
                    }
                }
                const key = try self.fmt("{s}|{s}|str", .{ objv.text, idv.text });
                const ck = try self.checkedIndex(buf, key, idv.text, try self.fmt("({s}).len", .{tmpv}));
                return .{
                    .text = try self.fmt("({s}).ptr[{s}]", .{ tmpv, ck }),
                    .ty = elem_ty,
                    .lvalue = true,
                };
            },
            .slice => |elem| {
                if (objv.stable and self.guardIndexSafe(objv.text, idx, objv.known_len)) {
                    self.countElimIter();
                    return .{ .text = try self.fmt("({s}).ptr[{s}]", .{ objv.text, idv.text }), .ty = elem.*, .lvalue = true };
                }
                const stc = try self.cType(objv.ty);
                const tmpv = try self.tmp("z_sl");
                try self.line(buf, "{s} {s} = {s};", .{ stc, tmpv, objv.text });
                // M2-20: proven index range [0, len) removes the check.
                if (objv.known_len) |ln| {
                    if (idv.known == null and idv.rmin != null and idv.rmax != null and idv.range_stable and
                        idv.rmin.? >= 0 and idv.rmax.? < @as(i128, @intCast(ln)))
                    {
                        self.countElimIter();
                        return .{ .text = try self.fmt("({s}).ptr[{s}]", .{ tmpv, idv.text }), .ty = elem.*, .lvalue = true };
                    }
                }
                if (self.loopIndexSafe(objv.text, idx, objv.ty, objv.known_len)) {
                    self.countElimIter();
                    return .{
                        .text = try self.fmt("({s}).ptr[{s}]", .{ tmpv, idv.text }),
                        .ty = elem.*,
                        .lvalue = true,
                    };
                }
                if (idv.known) |kv| {
                    if (objv.known_len) |ln| {
                        if (kv < 0 or kv >= @as(i128, @intCast(ln))) {
                            return self.cgErr("E0202", ast.exprSpan(e), "constant index {d} out of bounds for slice of length {d}", .{ kv, ln });
                        }
                        self.countElimConst();
                        return .{
                            .text = try self.fmt("({s}).ptr[{d}]", .{ tmpv, @as(usize, @intCast(kv)) }),
                            .ty = elem.*,
                            .lvalue = true,
                        };
                    }
                }
                const key = try self.fmt("{s}|{s}|slice", .{ objv.text, idv.text });
                const ck = try self.checkedIndex(buf, key, idv.text, try self.fmt("({s}).len", .{tmpv}));
                return .{
                    .text = try self.fmt("({s}).ptr[{s}]", .{ tmpv, ck }),
                    .ty = elem.*,
                    .lvalue = true,
                };
            },
            .array => |a| {
                if (objv.stable and self.guardIndexSafe(objv.text, idx, @as(?usize, @intCast(a.len)))) {
                    self.countElimIter();
                    if (objv.raw_array) {
                        return .{ .text = try self.fmt("({s})[{s}]", .{ objv.text, idv.text }), .ty = a.elem.*, .lvalue = true };
                    }
                    return .{ .text = try self.fmt("({s}).d[{s}]", .{ objv.text, idv.text }), .ty = a.elem.*, .lvalue = true };
                }
                var base: []const u8 = undefined;
                if (objv.raw_array) {
                    base = try self.fmt("({s})", .{objv.text});
                } else if (objv.stable) {
                    const atc = try self.cType(objv.ty);
                    base = try self.fmt("({s}).d", .{objv.text});
                    _ = atc;
                } else if (objv.lvalue) {
                    const atc = try self.cType(objv.ty);
                    const tp = try self.tmp("z_ap");
                    try self.line(buf, "{s}* {s} = &({s});", .{ atc, tp, objv.text });
                    base = try self.fmt("({s})->d", .{tp});
                } else {
                    const atc = try self.cType(objv.ty);
                    const tmpv = try self.tmp("z_ar");
                    try self.line(buf, "{s} {s} = {s};", .{ atc, tmpv, objv.text });
                    base = try self.fmt("({s}).d", .{tmpv});
                }
                // M2-20: proven index range [0, len) removes the check directly.
                if (idv.known == null and idv.rmin != null and idv.rmax != null and idv.range_stable and
                    idv.rmin.? >= 0 and idv.rmax.? < @as(i128, @intCast(a.len)))
                {
                    self.countElimIter();
                    return .{
                        .text = try self.fmt("{s}[{s}]", .{ base, idv.text }),
                        .ty = a.elem.*,
                        .lvalue = true,
                    };
                }
                // §8.4.3.4: induction variable bounded by this base's length.
                if (self.loopIndexSafe(objv.text, idx, objv.ty, objv.known_len)) {
                    self.countElimIter();
                    return .{
                        .text = try self.fmt("{s}[{s}]", .{ base, idv.text }),
                        .ty = a.elem.*,
                        .lvalue = true,
                    };
                }
                // §8.4.3.1 constant index: statically checked, no runtime check.
                if (idv.known) |kv| {
                    if (kv < 0 or kv >= @as(i128, @intCast(a.len))) {
                        return self.cgErr("E0202", ast.exprSpan(e), "constant index {d} out of bounds for array of length {d}", .{ kv, a.len });
                    }
                    self.countElimConst();
                    return .{
                        .text = try self.fmt("{s}[{d}]", .{ base, @as(usize, @intCast(kv)) }),
                        .ty = a.elem.*,
                        .lvalue = true,
                    };
                }
                const key = try self.fmt("{s}|{s}|arr{d}", .{ objv.text, idv.text, a.len });
                const ck = try self.checkedIndex(buf, key, idv.text, try self.fmt("{d}", .{a.len}));
                return .{
                    .text = try self.fmt("{s}[{s}]", .{ base, ck }),
                    .ty = a.elem.*,
                    .lvalue = true,
                };
            },
            .many_ptr, .raw_ptr => {
                // Raw pointers are the `unsafe` opt-out: no runtime bounds check
                // exists, so nothing is counted as eliminated here.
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
        const objv = try self.expr(buf, obj, null);
        const span = ast.exprSpan(e);
        switch (objv.ty) {
            .str => {
                const tmpv = try self.tmp("z_ss");
                try self.line(buf, "zstr {s} = {s};", .{ tmpv, objv.text });
                const sv = if (start) |sb| try self.expr(buf, sb, usizeTy()) else Val{ .text = "((size_t)0)", .ty = usizeTy(), .known = 0 };
                const ev = if (end) |en| try self.expr(buf, en, usizeTy()) else Val{ .text = try self.fmt("({s}).len", .{tmpv}), .ty = usizeTy() };
                const len_known = objv.known_len;
                // §8.4.3.3: statically valid constant range -> no runtime check.
                if (len_known) |ln| {
                    if (sv.known) |sk| {
                        const ek: ?i128 = if (ev.known) |x| x else if (end == null) @intCast(ln) else null;
                        if (ek) |e2| {
                            if (sk >= 0 and e2 >= sk and e2 <= @as(i128, @intCast(ln))) {
                                self.countElimMerge();
                                const st: usize = @intCast(sk);
                                const en2: usize = @intCast(e2);
                                return .{
                                    .text = try self.fmt("(zstr){{ (const uint8_t*)(({s}).ptr + {d}), {d} }}", .{ tmpv, st, en2 - st }),
                                    .ty = Ty.str,
                                    .known_len = en2 - st,
                                };
                            }
                            return self.cgErr("E0202", span, "constant slice range {d}..{d} out of bounds for string of length {d}", .{ sk, e2, ln });
                        }
                    }
                }
                // zrt_str_sub validates the range internally; it is not part of
                // the §8.4.5 benchmark's check-call regex, so not counted.
                const known_len: ?usize = if (sv.known != null and ev.known != null)
                    @intCast(ev.known.? - sv.known.?)
                else
                    null;
                return .{
                    .text = try self.fmt("zrt_str_sub({s}, (size_t)({s}), (size_t)({s}))", .{ tmpv, sv.text, ev.text }),
                    .ty = Ty.str,
                    .known_len = known_len,
                };
            },
            .slice => |elem| {
                const stc = try self.cType(objv.ty);
                const tmpv = try self.tmp("z_sl2");
                try self.line(buf, "{s} {s} = {s};", .{ stc, tmpv, objv.text });
                const sv = if (start) |sb| try self.expr(buf, sb, usizeTy()) else Val{ .text = "((size_t)0)", .ty = usizeTy(), .known = 0 };
                const ev = if (end) |en| try self.expr(buf, en, usizeTy()) else Val{ .text = try self.fmt("({s}).len", .{tmpv}), .ty = usizeTy() };
                const st = try self.tmp("z_st");
                const en2 = try self.tmp("z_en");
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ st, sv.text });
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ en2, ev.text });
                var known_len: ?usize = null;
                if (objv.known_len) |ln| {
                    if (sv.known) |sk| if (ev.known) |ek| {
                        if (sk >= 0 and ek >= sk and ek <= @as(i128, @intCast(ln))) {
                            self.countElimMerge();
                            known_len = @intCast(ek - sk);
                        } else {
                            return self.cgErr("E0202", span, "constant slice range {d}..{d} out of bounds for slice of length {d}", .{ sk, ek, ln });
                        }
                    };
                }
                if (known_len == null) {
                    try self.line(buf, "zrt_check_slice({s}, {s}, ({s}).len);", .{ st, en2, tmpv });
                    self.countCheck();
                }
                const new_ty = Ty{ .slice = try self.mk(elem.*) };
                const newc = try self.cType(new_ty);
                return .{
                    .text = try self.fmt("({s}){{ ({s}).ptr + {s}, {s} - {s} }}", .{ newc, tmpv, st, en2, st }),
                    .ty = new_ty,
                    .known_len = known_len,
                };
            },
            .array => |a| {
                const atc = try self.cType(objv.ty);
                var base: []const u8 = undefined;
                if (objv.stable) {
                    base = try self.fmt("({s}).d", .{objv.text});
                } else if (objv.lvalue) {
                    const tp = try self.tmp("z_ap2");
                    try self.line(buf, "{s}* {s} = &({s});", .{ atc, tp, objv.text });
                    base = try self.fmt("({s})->d", .{tp});
                } else {
                    const tv = try self.tmp("z_ar2");
                    try self.line(buf, "{s} {s} = {s};", .{ atc, tv, objv.text });
                    base = try self.fmt("({s}).d", .{tv});
                }
                const sv = if (start) |sb| try self.expr(buf, sb, usizeTy()) else Val{ .text = "((size_t)0)", .ty = usizeTy(), .known = 0 };
                const ev = if (end) |en| try self.expr(buf, en, usizeTy()) else Val{ .text = try self.fmt("((size_t){d})", .{a.len}), .ty = usizeTy(), .known = @intCast(a.len) };
                const st = try self.tmp("z_st");
                const en2 = try self.tmp("z_en");
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ st, sv.text });
                try self.line(buf, "size_t {s} = (size_t)({s});", .{ en2, ev.text });
                // §8.4.3.3: fixed-array range validated at compile time.
                var known_len: ?usize = null;
                if (sv.known) |sk| if (ev.known) |ek| {
                    if (sk >= 0 and ek >= sk and ek <= @as(i128, @intCast(a.len))) {
                        self.countElimMerge();
                        known_len = @intCast(ek - sk);
                    } else {
                        return self.cgErr("E0202", span, "constant slice range {d}..{d} out of bounds for array of length {d}", .{ sk, ek, a.len });
                    }
                };
                if (known_len == null) {
                    try self.line(buf, "zrt_check_slice({s}, {s}, (size_t){d});", .{ st, en2, a.len });
                    self.countCheck();
                }
                const new_ty = Ty{ .slice = try self.mk(a.elem.*) };
                const newc = try self.cType(new_ty);
                return .{
                    .text = try self.fmt("({s}){{ {s} + {s}, {s} - {s} }}", .{ newc, base, st, en2, st }),
                    .ty = new_ty,
                    .known_len = known_len,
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
                    // §8.4.3.2: fold constant negation (no overflow check needed).
                    if (v.known) |kv| {
                        const nv = -kv;
                        if (intFits(rty, nv)) {
                            self.countElimConst();
                            return .{ .text = try self.foldedIntText(rty, nv), .ty = rty, .known = nv, .rmin = nv, .rmax = nv, .range_stable = true };
                        }
                    }
                    // `zrt_neg_*` is a checked op but outside the benchmark's
                    // check-call regex, so it is not counted in `emitted`.
                    const sfx = try self.intSuffix(rty);
                    return .{ .text = try self.fmt("zrt_neg_{s}({s})", .{ sfx, v.text }), .ty = rty };
                }
                return .{ .text = try self.fmt("(-({s}))", .{v.text}), .ty = rty };
            },
            .not => {
                if (v.known) |kv| return .{ .text = if (kv == 0) "true" else "false", .ty = Ty.bool_, .known = if (kv == 0) @as(i128, 1) else 0 };
                return .{ .text = try self.fmt("(!({s}))", .{v.text}), .ty = Ty.bool_ };
            },
            .bit_not => {
                if (v.known) |kv| {
                    const nv = ~kv;
                    if (intFits(v.ty, nv)) return .{ .text = try self.foldedIntText(v.ty, nv), .ty = v.ty, .known = nv };
                }
                return .{ .text = try self.fmt("(~({s}))", .{v.text}), .ty = v.ty };
            },
            .deref => {
                const inner: Ty = switch (v.ty) {
                    .ptr => |p| p.child.*,
                    .raw_ptr => |p| p.child.*,
                    .many_ptr => |p| p.*,
                    else => Ty.unknown,
                };
                // M3-47:解引用指针得到的是 **lvalue**（C 中 `*(p)` 可写）。
                // 之前未标记 lvalue，导致 `(*p)[i] = v` 与 `(*p).d[i] = v` 一类写入
                // 被降级为对临时副本的赋值（静默丢弃）。数组用 `struct { T d[N]; }`
                // 表示，因此这里必须让下标写入落到 `(*(p)).d[i]` 上。
                return .{ .text = try self.fmt("(*({s}))", .{v.text}), .ty = inner, .lvalue = true };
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

    /// §8.4.3.2: prove an integer arithmetic op cannot overflow from operand
    /// value ranges (derived from literals/constants and loop induction bounds),
    /// then emit plain C arithmetic instead of a checked helper.
    fn tryRangeBinop(self: *Self, op: ast.BinaryOp, lv: Val, rv: Val) !?Val {
        if (!lv.range_stable or !rv.range_stable) return null;
        const alo = lv.rmin orelse return null;
        const ahi = lv.rmax orelse return null;
        const blo = rv.rmin orelse return null;
        const bhi = rv.rmax orelse return null;
        const int_ty: Ty = unifyIntTy(lv.ty, rv.ty) orelse (if (isIntLike(lv.ty)) lv.ty else if (isIntLike(rv.ty)) rv.ty else return null);
        // Identity simplifications that remove a checked helper entirely.
        switch (op) {
            .mod => {
                const d = rv.known orelse return null;
                if (d > 0 and alo >= 0 and ahi < d) {
                    self.countElimConst();
                    return .{ .text = lv.text, .ty = int_ty, .rmin = alo, .rmax = ahi, .known = lv.known, .range_stable = true };
                }
                // §8.4.3.2 M2-17: non-negative `x % C` is in [0, C-1]; the
                // index/accumulator arithmetic feeding it is already proven.
                if (d > 0 and alo >= 0) {
                    self.countElimConst();
                    return .{ .text = try self.fmt("(({s}) % ({s}))", .{ lv.text, rv.text }), .ty = int_ty, .rmin = 0, .rmax = d - 1, .range_stable = true };
                }
                return null;
            },
            .div => {
                const d = rv.known orelse return null;
                if (d > 0 and alo >= 0 and ahi < d) {
                    self.countElimConst();
                    return .{ .text = "0", .ty = int_ty, .rmin = 0, .rmax = 0, .known = 0, .range_stable = true };
                }
                return null;
            },
            else => {},
        }
        var lo: i128 = 0;
        var hi: i128 = 0;
        switch (op) {
            .add => {
                const a = @addWithOverflow(alo, blo);
                const b = @addWithOverflow(ahi, bhi);
                if (a[1] != 0 or b[1] != 0) return null;
                lo = a[0];
                hi = b[0];
            },
            .sub => {
                const a = @subWithOverflow(alo, bhi);
                const b = @subWithOverflow(ahi, blo);
                if (a[1] != 0 or b[1] != 0) return null;
                lo = a[0];
                hi = b[0];
            },
            .mul => {
                var mn: ?i128 = null;
                var mx: ?i128 = null;
                const pairs = [_][2]i128{ .{ alo, blo }, .{ alo, bhi }, .{ ahi, blo }, .{ ahi, bhi } };
                for (pairs) |pr| {
                    const m = @mulWithOverflow(pr[0], pr[1]);
                    if (m[1] != 0) return null;
                    mn = if (mn) |x| @min(x, m[0]) else m[0];
                    mx = if (mx) |x| @max(x, m[0]) else m[0];
                }
                lo = mn.?;
                hi = mx.?;
            },
            else => return null,
        }
        if (!rangeFits(int_ty, lo, hi)) return null;
        const o: []const u8 = switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            else => return null,
        };
        self.countElimConst();
        return .{
            .text = try self.fmt("({s}) {s} ({s})", .{ lv.text, o, rv.text }),
            .ty = int_ty,
            .rmin = lo,
            .rmax = hi,
            .range_stable = true,
        };
    }

    fn binaryExpr(self: *Self, buf: *Buf, e: *const ast.Expr, op: ast.BinaryOp, lhs: *const ast.Expr, rhs: *const ast.Expr, expect: ?Ty) !Val {
        if (op == .and_ or op == .or_) {
            const lv = try self.expr(buf, lhs, Ty.bool_);
            // M3-132: the RHS is emitted into its own `if (...) { ... }` block, and that block may
            // declare bounds-check temps (`z_ck*`). The dedupe cache is function-block scoped, so a
            // temp declared inside this block must not be reused by a later sibling block - that
            // produced C referencing an undeclared identifier. Clear the cache around the RHS.
            self.check_cache.clearRetainingCapacity();
            var fresh = Buf.init(self.alloc);
            const rv = try self.expr(&fresh, rhs, Ty.bool_);
            self.check_cache.clearRetainingCapacity();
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
        // §8.3 arithmetic typing: the checker already unified the operand types
        // for this node (`0 - a` with `a: i64` is i64 — a comptime literal
        // adopts the concrete operand type), so its recorded type is
        // authoritative for choosing the checked-arith helper width. Deciding
        // that width from the LEFT operand alone silently narrowed mixed-width
        // arithmetic to i32: `0 - a` emitted `zrt_sub_i32(0, a)` and the
        // helper's `int32_t` parameters truncated the 64-bit operand, so
        // `0 - 1099511627776` printed 0 while `-a` printed the right number.
        const declared = self.programTy(e);
        var want: ?Ty = if (declared) |d| (if (isIntLike(d)) d else null) else null;
        if (self.programTyIsComptimeInt(e)) {
            // The checker left this node at `comptime_int`: every operand is a
            // literal, so the width comes from the context instead. The
            // unannotated-`let` inference ladder hands one down
            // (`let b = 3000000000 + 0;` is i64); without one the historical
            // `i32` default stands.
            want = if (expect) |x| (if (isIntLike(x)) x else null) else null;
        }
        const lv = try self.expr(buf, lhs, want);
        const rv = try self.expr(buf, rhs, want orelse (if (isUnknown(lv.ty)) null else lv.ty));
        // §8.4.3.2: constant folding removes checked-arith calls at compile time.
        if (try self.tryFoldBinary(op, lv, rv)) |folded| return folded;
        if (try self.tryRangeBinop(op, lv, rv)) |ranged| return ranged;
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
        // The checker-recorded type wins; without one, unify the operand types
        // (`i32 x i64 -> i64`) instead of trusting the left operand.
        const int_ty: Ty = want orelse (unifyIntTy(lv.ty, rv.ty) orelse (if (!isUnknown(lv.ty)) lv.ty else rv.ty));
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
                    if (!std.mem.eql(u8, base, "rem")) self.countCheck();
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
                    self.countCheck();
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
        // 2) Explicit type arguments: `Box<i32> { ... }` (RFC-0007). The
        // checker normally writes the instance type into expr_types; this is
        // the fallback when only the literal carries type_args.
        if (agg == null and e.* == .struct_init and e.struct_init.type_args.len > 0) {
            const base_last = try self.lastPathComponent(type_name);
            var mangled: []const u8 = base_last;
            for (e.struct_init.type_args) |ta| {
                mangled = try self.fmt("{s}${s}", .{ mangled, try self.mangleRef(ta) });
            }
            if (self.inst_aggs.get(mangled)) |a| {
                agg = a;
            } else if (self.program) |p| {
                if (p.aggregates.get(mangled) != null) {
                    return self.cgErr("E0901", ast.exprSpan(e), "codegen: generic aggregate instance '{s}' was not registered for emission (checker should add a Program.instantiation)", .{mangled});
                }
            }
            if (agg == null) {
                return self.cgErr("E0901", ast.exprSpan(e), "codegen: explicit type arguments on struct literal do not resolve to a known instance ('{s}')", .{mangled});
            }
        }
        // 3) Expected type from the surrounding annotation/return type.
        if (agg == null) {
            if (expect) |t| agg = self.aggForTy(t);
        }
        // 4) Fall back to the literal's name (non-generic structs only).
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
        var range_map: ?*RangeMap = null;
        var all_known = fields.len != 0;
        for (fields, 0..) |fld, i| {
            const fld_info = self.fieldOf(a, fld.name) orelse
                return self.cgErr("E0901", fld.span, "codegen: unknown field '{s}' on '{s}'", .{ fld.name, a.name });
            const raw_fld = try self.expr(buf, fld.value, fld_info.ty);
            const fv = try self.coerce(raw_fld, fld_info.ty);
            try self.consumeOwner(buf, raw_fld, fld_info.ty);
            if (fv.known) |kv| {
                if (range_map == null) {
                    const m = try self.alloc.create(RangeMap);
                    m.* = RangeMap.init(self.alloc);
                    range_map = m;
                }
                try range_map.?.put(try self.alloc.dupe(u8, fld.name), .{ kv, kv });
            } else all_known = false;
            if (i != 0) try out.appendSlice(", ");
            try out.writer().print(".{s} = {s}", .{ try self.cIdent(fld.name), fv.text });
        }
        try out.appendSlice("}");
        return .{
            .text = out.items,
            .ty = Ty{ .named = a.name },
            .field_ranges = if (all_known) range_map else null,
            .range_stable = true,
        };
    }

    // -- M3-2: raw local fixed arrays (safe subset + escape analysis) ---------

    fn rawArrayAccessRoot(self: *Self, e: *const ast.Expr, name: []const u8) bool {
        return switch (e.*) {
            .ident => |x| std.mem.eql(u8, x.name, name),
            .index => |x| self.rawArrayAccessRoot(x.obj, name),
            else => false,
        };
    }

    fn rawIndexChainExprUses(self: *Self, e: *const ast.Expr, name: []const u8) bool {
        return switch (e.*) {
            .index => |x| self.rawIndexChainExprUses(x.obj, name) or self.exprUsesArrayValue(x.index, name),
            .ident => false,
            else => self.exprUsesArrayValue(e, name),
        };
    }

    fn exprUsesArrayValue(self: *Self, e: *const ast.Expr, name: []const u8) bool {
        return switch (e.*) {
            .ident => |x| std.mem.eql(u8, x.name, name),
            .index => |x| blk: {
                if (self.rawArrayAccessRoot(x.obj, name)) {
                    break :blk self.rawIndexChainExprUses(x.obj, name) or self.exprUsesArrayValue(x.index, name);
                }
                break :blk self.exprUsesArrayValue(x.obj, name) or self.exprUsesArrayValue(x.index, name);
            },
            .builtin => |b| blk: {
                if (std.mem.eql(u8, b.name, "@len") and b.args.len == 1) {
                    break :blk (self.rawArrayAccessRoot(b.args[0], name) == false) and self.exprUsesArrayValue(b.args[0], name);
                }
                for (b.args) |a| if (self.exprUsesArrayValue(a, name)) break :blk true;
                break :blk false;
            },
            .unary => |u| self.exprUsesArrayValue(u.operand, name),
            .cast => |c| self.exprUsesArrayValue(c.operand, name),
            .field => |f| blk: {
                if (self.rawArrayAccessRoot(f.obj, name)) break :blk true;
                break :blk self.exprUsesArrayValue(f.obj, name);
            },
            .slice_expr => |x| blk: {
                if (self.rawArrayAccessRoot(x.obj, name)) break :blk true;
                if (self.exprUsesArrayValue(x.obj, name)) break :blk true;
                if (x.start) |v| if (self.exprUsesArrayValue(v, name)) break :blk true;
                if (x.end) |v| if (self.exprUsesArrayValue(v, name)) break :blk true;
                break :blk false;
            },
            .call => |c| blk: {
                if (self.exprUsesArrayValue(c.callee, name)) break :blk true;
                for (c.args) |a| if (self.exprUsesArrayValue(a, name)) break :blk true;
                break :blk false;
            },
            .binary => |b| self.exprUsesArrayValue(b.lhs, name) or self.exprUsesArrayValue(b.rhs, name),
            .try_expr => |x| self.exprUsesArrayValue(x.operand, name),
            .try_block => |x| self.blockUsesArrayValue(x.block, name),
            .catch_expr => |x| self.exprUsesArrayValue(x.operand, name) or self.exprUsesArrayValue(x.handler, name),
            .orelse_expr => |x| self.exprUsesArrayValue(x.operand, name) or self.exprUsesArrayValue(x.fallback, name),
            .unwrap => |x| self.exprUsesArrayValue(x.operand, name),
            .enum_lit => |x| blk: {
                if (x.payload) |pl| break :blk self.exprUsesArrayValue(pl, name);
                break :blk false;
            },
            .struct_init => |x| blk: {
                for (x.fields) |f| if (self.exprUsesArrayValue(f.value, name)) break :blk true;
                break :blk false;
            },
            .array_lit => |x| blk: {
                for (x.elems) |el| if (self.exprUsesArrayValue(el, name)) break :blk true;
                break :blk false;
            },
            .if_expr => |x| blk: {
                for (x.branches) |br| {
                    if (self.exprUsesArrayValue(br.cond, name) or self.blockUsesArrayValue(br.then, name)) break :blk true;
                }
                if (x.else_block) |eb| break :blk self.blockUsesArrayValue(eb, name);
                break :blk false;
            },
            .match_expr => |x| blk: {
                if (self.exprUsesArrayValue(x.subject, name)) break :blk true;
                for (x.arms) |arm| if (self.blockUsesArrayValue(arm.body, name)) break :blk true;
                break :blk false;
            },
            .block => |b| self.blockUsesArrayValue(b, name),
            .unsafe_block => |x| self.blockUsesArrayValue(x.block, name),
            .scope_block => |x| self.blockUsesArrayValue(x.body, name),
            else => false,
        };
    }

    fn stmtUsesArrayValue(self: *Self, st: *const ast.Stmt, name: []const u8) bool {
        switch (st.*) {
            .let_decl => |x| if (x.init) |i| return self.exprUsesArrayValue(i, name),
            .expr_stmt => |x| return self.exprUsesArrayValue(x.expr, name),
            .assign => |x| return self.exprUsesArrayValue(x.target, name) or self.exprUsesArrayValue(x.value, name),
            .return_stmt => |x| if (x.value) |v| return self.exprUsesArrayValue(v, name),
            .while_stmt => |x| return self.exprUsesArrayValue(x.cond, name) or self.blockUsesArrayValue(x.body, name),
            .for_stmt => |x| return self.exprUsesArrayValue(x.iter, name) or self.blockUsesArrayValue(x.body, name),
            .block_stmt => |x| return self.blockUsesArrayValue(x.block, name),
            .defer_stmt => |x| return self.stmtUsesArrayValue(x.body, name),
            .spawn_stmt => |x| return self.exprUsesArrayValue(x.callee, name),
            .break_stmt, .continue_stmt => {},
        }
        return false;
    }

    fn blockUsesArrayValue(self: *Self, b: *const ast.Block, name: []const u8) bool {
        for (b.stmts) |st| if (self.stmtUsesArrayValue(st, name)) return true;
        if (b.tail) |t| return self.exprUsesArrayValue(t, name);
        return false;
    }

    fn arrayLocalCanBeRaw(self: *Self, x: *const ast.Stmt, name: []const u8, raw_ty: ?Ty) bool {
        const aty = raw_ty orelse return false;
        if (aty != .array) return false;
        if (x.let_decl.init == null) return false;
        const init_e = x.let_decl.init.?;
        if (init_e.* != .array_lit and init_e.* != .comptime_block) return false;
        const f = self.cur_fn orelse return false;
        const body = f.decl.body orelse return false;
        if (self.blockUsesArrayValue(body, name)) return false;
        return true;
    }

    fn arrayLit(self: *Self, buf: *Buf, e: *const ast.Expr, maybe_ty: ?*ast.TypeRef, elems: []const *ast.Expr) !Val {
        _ = e;
        const raw_outer = self.raw_array_init;
        self.raw_array_init = false;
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
        if (raw_outer) {
            try out.appendSlice("{");
        } else {
            try out.writer().print("({s}){{ .d = {{", .{atc});
        }
        var scalar_lo: ?i128 = null;
        var scalar_hi: ?i128 = null;
        var field_map: ?*RangeMap = null;
        var field_ok = elems.len != 0;
        if (elems.len == 0) {
            try out.appendSlice("0");
        } else {
            for (elems, 0..) |el, i| {
                const raw_el = try self.expr(buf, el, elem_ty);
                const ev = try self.coerce(raw_el, elem_ty);
                try self.consumeOwner(buf, raw_el, elem_ty);
                if (ev.rmin != null and ev.rmax != null) {
                    const lo = ev.rmin.?;
                    const hi = ev.rmax.?;
                    scalar_lo = if (scalar_lo) |x| @min(x, lo) else lo;
                    scalar_hi = if (scalar_hi) |x| @max(x, hi) else hi;
                } else {
                    scalar_lo = null;
                    scalar_hi = null;
                }
                if (ev.field_ranges) |fm| {
                    if (field_map == null) {
                        const m = try self.alloc.create(RangeMap);
                        m.* = RangeMap.init(self.alloc);
                        var it = fm.iterator();
                        while (it.next()) |entry| try m.put(try self.alloc.dupe(u8, entry.key_ptr.*), entry.value_ptr.*);
                        field_map = m;
                    } else {
                        // Intersect: drop fields missing in this element.
                        var missing = std.ArrayList([]const u8).init(self.alloc);
                        var it = field_map.?.iterator();
                        while (it.next()) |entry| {
                            if (fm.get(entry.key_ptr.*)) |r| {
                                entry.value_ptr.* = .{ @min(entry.value_ptr.*[0], r[0]), @max(entry.value_ptr.*[1], r[1]) };
                            } else {
                                try missing.append(entry.key_ptr.*);
                            }
                        }
                        for (missing.items) |nm| _ = field_map.?.remove(nm);
                    }
                } else field_ok = false;
                if (i != 0) try out.appendSlice(", ");
                try out.appendSlice(ev.text);
            }
        }
        if (raw_outer) {
            try out.appendSlice("}");
        } else {
            try out.appendSlice("} }");
        }
        return .{
            .text = out.items,
            .ty = aty,
            .rmin = scalar_lo,
            .rmax = scalar_hi,
            .field_ranges = if (field_ok) field_map else null,
            .range_stable = true,
        };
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
            try self.consumeOwner(buf, v, pty);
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
                try self.consumeOwner(buf, v, v.ty);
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

    /// Conservative "this block cannot fall through" check; used to avoid
    /// emitting unreachable normal-cleanup code after a `return`/`break` inside
    /// a scope body (the early-exit path already emitted cancel+leave).
    fn stmtDiverges(self: *Self, st: *const ast.Stmt) bool {
        switch (st.*) {
            .return_stmt, .break_stmt, .continue_stmt => return true,
            .block_stmt => |x| return self.blockDivergesCodegen(x.block),
            .expr_stmt => |x| return self.exprDiverges(x.expr),
            else => return false,
        }
    }

    fn exprDiverges(self: *Self, e: *const ast.Expr) bool {
        switch (e.*) {
            .if_expr => |x| {
                if (x.else_block == null) return false;
                for (x.branches) |br| {
                    if (!self.blockDivergesCodegen(br.then)) return false;
                }
                return self.blockDivergesCodegen(x.else_block.?);
            },
            .block => |b| return self.blockDivergesCodegen(b),
            .unsafe_block => |x| return self.blockDivergesCodegen(x.block),
            .scope_block => |x| return self.blockDivergesCodegen(x.body),
            else => return false,
        }
    }

    fn blockDivergesCodegen(self: *Self, b: *const ast.Block) bool {
        if (b.stmts.len == 0) return false;
        return self.stmtDiverges(b.stmts[b.stmts.len - 1]);
    }

    /// RFC-0009: `scope { ... }` — enter a runtime scope, model its cleanup as a
    /// defer entry (so every exit path unwinds it), then leave + join with first
    /// child error propagation.
    fn scopeBlock(self: *Self, buf: *Buf, x: anytype) !void {
        self.scope_seq += 1;
        const sv = try self.fmt("z_sc_{d}", .{self.scope_seq});
        try self.line(buf, "zrt_scope* {s} = zrt_scope_enter();", .{sv});
        const entry_idx = self.defer_stack.items.len;
        try self.defer_stack.append(.{ .scope = self.scope_seq, .kind = .scope, .scope_var = sv });
        try self.scope_vars.append(sv);
        try self.pushScope();
        try self.line(buf, "{{", .{});
        self.indent += 1;
        for (x.body.stmts) |st| try self.stmt(buf, st, false);
        if (x.body.tail) |tail| {
            const v = try self.expr(buf, tail, null);
            try self.line(buf, "(void)({s});", .{v.text});
        }
        // Normal path: body defers first, then leave/join; a child error
        // propagates out (RFC-0009 §错误传播) after unwinding outer scopes.
        // If the body cannot fall through, the early-exit path already emitted
        // cancel+leave, so do not emit unreachable normal cleanup.
        if (!self.blockDivergesCodegen(x.body)) {
            try self.emitDefersTo(buf, entry_idx + 1);
            try self.emitScopeNormalLeave(buf, entry_idx);
        }
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        while (self.defer_stack.items.len > entry_idx) _ = self.defer_stack.pop();
        _ = self.scope_vars.pop();
        self.popScope();
    }

    fn emitScopeNormalLeave(self: *Self, buf: *Buf, entry_idx: usize) !void {
        const scope_var = self.defer_stack.items[entry_idx].scope_var;
        const t = try self.tmp("z_serr");
        try self.line(buf, "uint32_t {s} = (uint32_t)zrt_scope_leave({s});", .{ t, scope_var });
        try self.line(buf, "if ({s} != 0u) {{", .{t});
        self.indent += 1;
        try self.emitCleanupBelow(buf, 0, entry_idx, true);
        try self.rawReturnErr(buf, t);
        self.indent -= 1;
        try self.line(buf, "}}", .{});
    }

    fn emitPropagateUnion(self: *Self, buf: *Buf, t: []const u8) !void {
        try self.emitDefersAll(buf);
        switch (self.fn_ret) {
            .error_union => {
                const rc = try self.cType(self.fn_ret);
                const tgt = try self.tmp("z_pe_ret");
                try self.line(buf, "{s} {s} = {{0}};", .{ rc, tgt });
                try self.line(buf, "{s}.err = {s}.err;", .{ tgt, t });
                try self.line(buf, "memcpy({s}.z_payload, {s}.z_payload, 16);", .{ tgt, t });
                try self.line(buf, "return {s};", .{tgt});
            },
            else => return self.cgErr("E0901", .{}, "codegen: error propagation inside a non-fallible function", .{}),
        }
    }

    fn propagate(self: *Self, buf: *Buf, v: Val) anyerror!void {
        const inner = errInner(v.ty) orelse
            return self.cgErr("E0901", .{}, "codegen: internal: propagate() on a non-error-union value", .{});
        if (isVoid(inner)) {
            const etc = try self.cType(v.ty);
            const t = try self.tmp("z_pe");
            try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
            try self.line(buf, "if ({s}.err != 0u) {{", .{t});
            self.indent += 1;
            try self.emitPropagateUnion(buf, t);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
        } else {
            const etc = try self.cType(v.ty);
            const t = try self.tmp("z_pe");
            try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
            try self.line(buf, "if ({s}.err != 0u) {{", .{t});
            self.indent += 1;
            try self.emitPropagateUnion(buf, t);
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
            // Aggregates (str/slice/array/optional/error-union/named) need brace
            // initialization for their payload field: `.val = 0` on a zstr would
            // trigger -Wmissing-field-initializers / -Wmissing-braces.
            .slice, .array, .str, .optional, .error_union, .named => "{0}",
            .void, .bool_, .char_, .int, .float, .many_ptr, .ptr, .raw_ptr, .func, .error_code, .null_ty, .unknown => "0",
        };
    }

    fn maybeAutoTry(self: *Self, buf: *Buf, v: Val) !Val {
        if (self.auto_try_depth == 0) return v;
        if (!isErrorUnion(v.ty)) return v;
        const inner = errInner(v.ty).?;
        if (isVoid(inner)) {
            const etc = try self.cType(v.ty);
            const t = try self.tmp("z_at");
            try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
            try self.line(buf, "if ({s}.err != 0u) {{", .{t});
            self.indent += 1;
            try self.emitPropagateUnion(buf, t);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const etc = try self.cType(v.ty);
        const t = try self.tmp("z_at");
        try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
        try self.line(buf, "if ({s}.err != 0u) {{", .{t});
        self.indent += 1;
        try self.emitPropagateUnion(buf, t);
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        return .{ .text = try self.fmt("{s}.val", .{t}), .ty = inner };
    }

    fn emitReturnErr(self: *Self, buf: *Buf, code_text: []const u8) !void {
        try self.emitDefersAll(buf);
        switch (self.fn_ret) {
            .error_union => |inner| {
                const rc = try self.cType(self.fn_ret);
                if (isVoid(inner.*)) {
                    try self.line(buf, "return ({s}){{ .err = {s}, .z_payload = {{0}} }};", .{ rc, code_text });
                } else {
                    const zi = self.zeroInitText(inner.*);
                    try self.line(buf, "return ({s}){{ .err = {s}, .z_payload = {{0}}, .val = {s} }};", .{ rc, code_text, zi });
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
            const etc = try self.cType(v.ty);
            const t = try self.tmp("z_te");
            try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
            try self.line(buf, "if ({s}.err != 0u) {{", .{t});
            self.indent += 1;
            try self.emitPropagateUnion(buf, t);
            self.indent -= 1;
            try self.line(buf, "}}", .{});
            return .{ .text = "((void)0)", .ty = Ty.void };
        }
        const etc = try self.cType(v.ty);
        const t = try self.tmp("z_te");
        try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
        try self.line(buf, "if ({s}.err != 0u) {{", .{t});
        self.indent += 1;
        try self.emitPropagateUnion(buf, t);
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        return .{ .text = try self.fmt("{s}.val", .{t}), .ty = inner, .owner_flag = v.owner_flag };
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
            const etc = try self.cType(v.ty);
            const t = try self.tmp("z_ce");
            try self.line(buf, "{s} {s} = {s};", .{ etc, t, v.text });
            try self.line(buf, "if ({s}.err != 0u) {{", .{t});
            self.indent += 1;
            try self.pushScope();
            const ep_payload = try self.tmp("z_ep");
            try self.line(buf, "uint8_t {s}[16];", .{ep_payload});
            try self.line(buf, "memcpy({s}, {s}.z_payload, 16);", .{ ep_payload, t });
            if (binding) |bn| {
                const bc = try self.cIdent(bn);
                try self.line(buf, "uint32_t {s} = {s}.err;", .{ bc, t });
                try self.line(buf, "(void){s};", .{bc});
                try self.registerLocal(bn, bc, Ty.error_code, false);
                if (self.scopes.items.len != 0) {
                    const top = &self.scopes.items[self.scopes.items.len - 1];
                    if (top.getPtr(bn)) |loc| loc.err_payload = ep_payload;
                }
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
        const ep_payload = try self.tmp("z_ep");
        try self.line(buf, "uint8_t {s}[16];", .{ep_payload});
        try self.line(buf, "memcpy({s}, {s}.z_payload, 16);", .{ ep_payload, t });
        if (binding) |bn| {
            const bc = try self.cIdent(bn);
            try self.line(buf, "uint32_t {s} = {s}.err;", .{ bc, t });
            try self.line(buf, "(void){s};", .{bc});
            try self.registerLocal(bn, bc, Ty.error_code, false);
            if (self.scopes.items.len != 0) {
                const top = &self.scopes.items[self.scopes.items.len - 1];
                if (top.getPtr(bn)) |loc| loc.err_payload = ep_payload;
            }
        }
        const hv = try self.expr(buf, handler, rty);
        if (!isVoid(rty)) try self.line(buf, "{s} = {s};", .{ slot, hv.text });
        self.popScope();
        self.indent -= 1;
        try self.line(buf, "}}", .{});
        return .{ .text = slot, .ty = rty, .owner_flag = v.owner_flag };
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
        return .{ .text = try self.fmt("({s}).val", .{t}), .ty = inner, .owner_flag = v.owner_flag };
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

    fn covBranchCond(self: *Self, buf: *Buf, path: []const u8, ln: u32, cond_text: []const u8) ![]const u8 {
        if (self.opts.coverage) {
            if (self.covBranchOf(path, ln)) |idx| {
                const bt = try self.tmp("z_bt");
                try self.line(buf, "bool {s} = ({s});", .{ bt, cond_text });
                try self.line(buf, "z_cov_br_total[{d}]++;", .{idx});
                try self.line(buf, "if ({s}) z_cov_br_true[{d}]++;", .{ bt, idx });
                return bt;
            }
        }
        return cond_text;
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
            const has_text = try self.fmt("{s}.has", .{otmp});
            const cond_text = try self.covBranchCond(&cb, self.cur_module_path, ast.exprSpan(br.cond).line, has_text);
            try self.line(&cb, "if ({s}) {{", .{cond_text});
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
            const cond_text = try self.covBranchCond(&cb, self.cur_module_path, ast.exprSpan(br.cond).line, cv.text);
            try self.raw(buf, cb.items);
            try self.line(buf, "if ({s}) {{", .{cond_text});
            self.indent += 1;
            // §8.4.3.1: bounds facts from the condition hold in the then-branch.
            const gsave = self.guard_facts.items.len;
            try self.addGuardFacts(br.cond);
            try self.blockScoped(buf, br.then, rty, false, slot);
            self.truncateGuardFacts(gsave);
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
        try self.emitMatchChain(buf, m, 0, stmp, subj_ty, en, slot, rty, err_guard, subj.err_payload);
        if (slot) |s| return .{ .text = s, .ty = rty };
        return .{ .text = "((void)0)", .ty = Ty.void };
    }

    fn emitMatchChain(self: *Self, buf: *Buf, m: *const ast.MatchExpr, idx: usize, stmp: []const u8, subj_ty: Ty, en: ?*EnumInfoC, slot: ?[]const u8, rty: Ty, err_guard: ?[]const u8, err_payload: ?[]const u8) !void {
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
            try self.emitMatchArmBody(buf, arm, en, stmp, slot, rty, isErrCodeTy(subj_ty), err_payload);
            return;
        }
        try self.line(buf, "if ({s}) {{", .{cond.?});
        self.indent += 1;
        try self.emitMatchArmBody(buf, arm, en, stmp, slot, rty, isErrCodeTy(subj_ty), err_payload);
        self.indent -= 1;
        try self.line(buf, "}} else {{", .{});
        self.indent += 1;
        try self.emitMatchChain(buf, m, idx + 1, stmp, subj_ty, en, slot, rty, err_guard, err_payload);
        self.indent -= 1;
        try self.line(buf, "}}", .{});
    }

    fn emitMatchArmBody(self: *Self, buf: *Buf, arm: ast.MatchExpr.Arm, en: ?*EnumInfoC, stmp: []const u8, slot: ?[]const u8, rty: Ty, is_err_subj: bool, err_payload: ?[]const u8) !void {
        try self.pushScope();
        switch (arm.pattern) {
            .variant => |p| {
                if (p.binding) |bn| {
                    if (is_err_subj) {
                        const pty = self.errorPayloadTy(p.name) orelse {
                            return self.cgErr("E0901", p.span, "codegen: error variant '{s}' has no payload type (checker E0606)", .{p.name});
                        };
                        const payload = err_payload orelse {
                            return self.cgErr("E0901", p.span, "codegen: error payload slot is not available for binding '{s}'", .{bn});
                        };
                        const pc = try self.cType(pty);
                        try self.emitPayloadFitCheck(buf, pc);
                        const bc = try self.cIdent(bn);
                        try self.line(buf, "{s} {s};", .{ pc, bc });
                        try self.line(buf, "memcpy(&{s}, {s}, sizeof({s}));", .{ bc, payload, pc });
                        try self.line(buf, "(void){s};", .{bc});
                        try self.registerLocal(bn, bc, pty, false);
                    } else if (en) |ei| {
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

    /// RFC-0006: `d.vt->slotN(d.ptr, args...)` with slot index from the
    /// interface's declaration-ordered `method_names`.
    fn emitDynCall(self: *Self, buf: *Buf, iface: []const u8, recv: Val, mname: []const u8, args: []const *ast.Expr, callee_expr: *const ast.Expr) !Val {
        const info = self.ifaceInfoOf(iface) orelse
            return self.cgErr("E0901", ast.exprSpan(callee_expr), "codegen: dyn interface '{s}' is not registered", .{iface});
        var slot: ?usize = null;
        for (info.method_names, 0..) |n, i| {
            if (std.mem.eql(u8, n, mname)) {
                slot = i;
                break;
            }
        }
        const slot_i = slot orelse
            return self.cgErr("E0901", ast.exprSpan(callee_expr), "codegen: dyn interface '{s}' has no method '{s}' (E0203 from the checker)", .{ iface, mname });
        const mdecl = info.methods.get(mname) orelse
            return self.cgErr("E0901", ast.exprSpan(callee_expr), "codegen: interface method '{s}.{s}' has no declaration", .{ iface, mname });
        const dyn_c = try self.ensureDyn(iface);
        const tmp_name = try self.tmp("z_dynv");
        const recv_text = if (isPtrLike(recv.ty)) try self.fmt("(*({s}))", .{recv.text}) else recv.text;
        try self.line(buf, "{s} {s} = {s};", .{ dyn_c, tmp_name, recv_text });
        var out = Buf.init(self.alloc);
        try out.writer().print("({s}).vt->slot{d}(({s}).ptr", .{ tmp_name, slot_i, tmp_name });
        var arg_idx: usize = 0;
        for (mdecl.params, 0..) |prm, i| {
            if (i == 0 and prm.is_self) continue;
            if (arg_idx >= args.len) {
                return self.cgErr("E0901", ast.exprSpan(callee_expr), "codegen: too few arguments for dyn call '{s}'", .{mname});
            }
            const expect_ty = try self.tyFromRef(prm.ty);
            const raw_arg = try self.expr(buf, args[arg_idx], expect_ty);
            const av = try self.coerce(raw_arg, expect_ty);
            try self.consumeOwner(buf, raw_arg, expect_ty);
            try out.writer().print(", {s}", .{av.text});
            arg_idx += 1;
        }
        if (arg_idx != args.len) {
            return self.cgErr("E0901", ast.exprSpan(callee_expr), "codegen: too many arguments for dyn call '{s}'", .{mname});
        }
        try out.append(')');
        const ret_ty: Ty = if (mdecl.ret) |r| try self.tyFromRef(r) else Ty.void;
        return .{ .text = out.items, .ty = ret_ty };
    }

    /// RFC-0011: C function-pointer indirect call `f(args...)` where `callee` is
    /// a value of `fn (...)` type (parameter/local/field/cast/unsafe deref).
    fn emitIndirectCall(self: *Self, buf: *Buf, callee: *const ast.Expr, args: []const *ast.Expr, at: *const ast.Expr) !Val {
        const cv = try self.expr(buf, callee, null);
        return self.emitIndirectCallVal(buf, cv, args, at);
    }

    fn emitIndirectCallVal(self: *Self, buf: *Buf, cv: Val, args: []const *ast.Expr, at: *const ast.Expr) !Val {
        const f = switch (cv.ty) {
            .func => |ft| ft,
            else => return self.cgErr("E0901", ast.exprSpan(at), "codegen: callee is not a function value (missing checker type?)", .{}),
        };
        var out = Buf.init(self.alloc);
        try out.writer().print("({s})(", .{cv.text});
        var i: usize = 0;
        for (f.params) |p| {
            if (i >= args.len) {
                return self.cgErr("E0901", ast.exprSpan(at), "codegen: too few arguments for indirect call", .{});
            }
            const raw_arg = try self.expr(buf, args[i], p);
            const av = try self.coerce(raw_arg, p);
            try self.consumeOwner(buf, raw_arg, p);
            if (i != 0) try out.appendSlice(", ");
            try out.appendSlice(av.text);
            i += 1;
        }
        if (i != args.len) {
            return self.cgErr("E0901", ast.exprSpan(at), "codegen: too many arguments for indirect call", .{});
        }
        try out.append(')');
        return .{ .text = out.items, .ty = f.ret.* };
    }

    fn callExpr(self: *Self, buf: *Buf, call_expr: *const ast.Expr, callee: *const ast.Expr, args: []const *ast.Expr) !Val {
        // §8.4.3.1 safety: an unknown call may mutate any base; drop guard facts.
        self.invalidateAllGuardFacts();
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
                // RFC-0011: `f(x)` where `f` is a local/parameter of `fn` type.
                if (self.exprTy(callee, null) catch Ty.unknown == .func) {
                    return self.maybeAutoTry(buf, try self.emitIndirectCall(buf, callee, args, callee));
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
                // RFC-0006 §method call: dyn receiver -> vtable indirect call.
                if (self.dynIfaceOfTy(recv_ty)) |iface| {
                    return self.emitDynCall(buf, iface, recv, x.name, args, callee);
                }
                if (self.resolveMethod(recv_ty, x.name)) |method| {
                    return self.maybeAutoTry(buf, try self.emitCall(buf, method, .{ .recv = recv, .via_ptr = via_ptr }, args, callee));
                }
                // RFC-0011: not a method — `obj.field(args)` where the field is a
                // function pointer (HTTP handler fields, function-pointer tables).
                if (self.aggForTy(recv_ty)) |agg| {
                    if (self.fieldOf(agg, x.name)) |fld| {
                        const sep: []const u8 = if (isPtrLike(recv.ty)) "->" else ".";
                        const fv = Val{
                            .text = try self.fmt("(({s}){s}{s})", .{ recv.text, sep, try self.cIdent(x.name) }),
                            .ty = fld.ty,
                            .lvalue = true,
                        };
                        if (isFuncTy(fv.ty)) {
                            return self.maybeAutoTry(buf, try self.emitIndirectCallVal(buf, fv, args, callee));
                        }
                    }
                }
                return self.cgErr("E0901", ast.exprSpan(callee), "codegen: no method or function-pointer field '{s}' for receiver (checker should have caught this)", .{x.name});
            },
            else => {
                // RFC-0011: `((fn_type)(uintptr_t)user)(...)` and other computed
                // function-pointer values (cast/deref/unwrap in unsafe bridges).
                if (self.exprTy(callee, null) catch Ty.unknown == .func) {
                    return self.maybeAutoTry(buf, try self.emitIndirectCall(buf, callee, args, callee));
                }
                return self.cgErr("E0901", ast.exprSpan(callee), "codegen: unsupported call target in M1", .{});
            },
        }
    }

    const RecvArg = struct {
        recv: Val,
        via_ptr: bool,
    };

    fn emitCall(self: *Self, buf: *Buf, f: *FnInfo, maybe_recv: ?RecvArg, args: []const *ast.Expr, at: *const ast.Expr) !Val {
        var out = Buf.init(self.alloc);
        var callee_name = f.c_name;
        var explicit_deinit = false;
        if (maybe_recv) |r| {
            const base_ty: Ty = switch (r.recv.ty) {
                .ptr => |p| p.child.*,
                .raw_ptr => |p| p.child.*,
                else => r.recv.ty,
            };
            if (self.deinitMethod(base_ty)) |dt| {
                if (dt == f) {
                    explicit_deinit = true;
                    if (self.aggForTy(base_ty)) |agg| callee_name = try self.destroyForAggregate(agg);
                }
            }
        }
        try out.appendSlice(callee_name);
        try out.append('(');
        var first = true;
        var arg_idx: usize = 0;
        for (f.params) |p| {
            if (p.is_self) {
                const recv = maybe_recv orelse
                    return self.cgErr("E0901", ast.exprSpan(at), "codegen: method '{s}' needs a receiver", .{f.decl.name});
                if (explicit_deinit) {
                    // The synthesized destructor includes all owned fields. The
                    // ownership guard prevents scope exit from destroying them again.
                    if (recv.recv.owner_flag) |flag| try self.line(buf, "{s} = false;", .{flag});
                } else {
                    try self.consumeOwner(buf, recv.recv, p.ty);
                }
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
            try self.consumeOwner(buf, raw_arg, p.ty);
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

    fn builtinExpr(self: *Self, buf: *Buf, name: []const u8, args: []const *ast.Expr, type_arg: ?*const ast.TypeRef, span: diag.Span, expect: ?Ty) !Val {
        _ = expect;
        if (std.mem.eql(u8, name, "@print") or std.mem.eql(u8, name, "@println")) {
            if (args.len != 1) return self.cgErr("E0901", span, "codegen: {s} takes exactly 1 argument", .{name});
            const v = try self.expr(buf, args[0], Ty.str);
            const fn_name: []const u8 = if (std.mem.eql(u8, name, "@print")) "zrt_print" else "zrt_println";
            return .{ .text = try self.fmt("{s}({s})", .{ fn_name, v.text }), .ty = Ty.void };
        }
        if (std.mem.eql(u8, name, "@now_ns")) {
            // CLOCK_MONOTONIC 纳秒（M3-288 第 229 轮）：运行时已提供 `zrt_now_ns()`。
            return .{ .text = try self.fmt("zrt_now_ns()", .{}), .ty = Ty{ .int = .{ .bits = 64, .signed = false } } };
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
            if (self.lenHoistFor(v.text)) |temp| {
                var hv = Val{ .text = temp, .ty = usizeTy(), .known_len = v.known_len };
                if (v.known_len) |n| hv.known = @intCast(n);
                return hv;
            }
            switch (v.ty) {
                .array => |a| return .{ .text = try self.fmt("((size_t){d})", .{a.len}), .ty = usizeTy() },
                .many_ptr => return self.cgErr("E0901", span, "codegen: @len on a many-pointer is not supported in M1", .{}),
                else => return .{ .text = try self.fmt("((size_t)({s}).len)", .{v.text}), .ty = usizeTy() },
            }
        }
        if (std.mem.eql(u8, name, "@sizeOf")) {
            // RFC-0007: `@sizeOf(Type)` — the parser hands us a TypeRef.
            if (type_arg) |tr| {
                const ty = try self.tyFromRef(tr);
                const c = try self.cType(ty);
                return .{ .text = try self.fmt("((size_t)sizeof({s}))", .{c}), .ty = usizeTy() };
            }
            if (args.len != 1) return self.cgErr("E0901", span, "codegen: @sizeOf takes 1 argument", .{});
            // Type-name form: `@sizeOf(i32)`, `@sizeOf(Box<i32>)`, `@sizeOf(dyn Shape)`.
            if (args[0].* == .ident) {
                const tname = args[0].ident.name;
                if (dynIfaceOfName(tname)) |iface| {
                    const dn = try self.ensureDyn(iface);
                    return .{ .text = try self.fmt("((size_t)sizeof({s}))", .{dn}), .ty = usizeTy() };
                }
                if (isPrimitiveName(tname) or self.aggs.contains(tname) or self.enums.contains(tname) or
                    self.inst_aggs.contains(tname) or self.inst_enums.contains(tname))
                {
                    const c = try self.ensureNamed(tname);
                    return .{ .text = try self.fmt("((size_t)sizeof({s}))", .{c}), .ty = usizeTy() };
                }
            }
            const v = try self.expr(buf, args[0], null);
            return .{ .text = try self.fmt("((size_t)sizeof({s}))", .{v.text}), .ty = usizeTy() };
        }
        return self.cgErr("E0901", span, "codegen: unknown builtin '{s}' (M1 §7)", .{name});
    }

    /// RFC-0009: `spawn f(args);` / `detach f(args);`.
    /// One args struct + one static thunk per site; arguments are evaluated in
    /// the parent and copied into the args block; the thunk returns the callee's
    /// error code in the low 32 bits (0 = ok).
    const SpawnField = struct { name: []const u8, ty: Ty, text: []const u8 };

    fn spawnStmt(self: *Self, buf: *Buf, x: anytype) !void {
        const call = switch (x.callee.*) {
            .call => |c| c,
            else => return self.cgErr("E0901", x.span, "codegen: spawn/detach requires a call expression", .{}),
        };
        const target = call.callee;
        var info: ?*FnInfo = null;
        var recv: ?Val = null;
        // Generic spawn: checker records the monomorphized call on the call node.
        if (self.program) |p| {
            if (p.mangledCall(x.callee)) |mangled| {
                info = self.ensureInstFn(mangled) orelse
                    return self.cgErr("E0901", ast.exprSpan(x.callee), "codegen: no instantiation for spawn target '{s}'", .{mangled});
                if (info.?.is_method) {
                    const fx = switch (target.*) {
                        .field => |f| f,
                        else => return self.cgErr("E0901", ast.exprSpan(target), "codegen: method spawn target needs a receiver", .{}),
                    };
                    recv = try self.expr(buf, fx.obj, null);
                }
            }
        }
        if (info == null) switch (target.*) {
            .ident => |id| {
                const f = self.resolveFn(self.cur_module, id.name) orelse
                    return self.cgErr("E0901", id.span, "codegen: spawn target '{s}' is not a resolved function (checker E0713)", .{id.name});
                if (f.decl.generics.len != 0) {
                    return self.cgErr("E0901", id.span, "codegen: generic spawn target '{s}' was not monomorphized (checker should fill call_mangled)", .{id.name});
                }
                info = f;
            },
            .field => |fx| {
                var handled = false;
                if (fx.obj.* == .ident and self.lookupLocal(fx.obj.ident.name) == null) {
                    if (self.resolveAlias(self.cur_module, fx.obj.ident.name)) |mod| {
                        if (self.resolveModuleFn(mod, fx.name)) |f| {
                            if (f.decl.generics.len != 0) {
                                return self.cgErr("E0901", ast.exprSpan(target), "codegen: generic spawn target '{s}' was not monomorphized", .{fx.name});
                            }
                            info = f;
                            handled = true;
                        }
                    }
                }
                if (!handled) {
                    const r = try self.expr(buf, fx.obj, null);
                    var rty = r.ty;
                    switch (rty) {
                        .ptr => |p2| rty = p2.child.*,
                        .raw_ptr => |p2| rty = p2.child.*,
                        else => {},
                    }
                    const m = self.resolveMethod(rty, fx.name) orelse
                        return self.cgErr("E0901", ast.exprSpan(target), "codegen: no method '{s}' for spawn receiver", .{fx.name});
                    info = m;
                    recv = r;
                }
            },
            else => return self.cgErr("E0901", ast.exprSpan(target), "codegen: spawn target must be a named function or method (E0713)", .{}),
        };
        const f = info.?;
        var fields = std.ArrayList(SpawnField).init(self.alloc);
        // Receiver first (methods): borrow if the method takes `&Self`, copy otherwise.
        if (f.is_method) {
            const r = recv orelse
                return self.cgErr("E0901", ast.exprSpan(target), "codegen: spawn method '{s}' needs a receiver", .{f.decl.name});
            var self_param: ?ParamC = null;
            for (f.params) |p2| {
                if (p2.is_self) {
                    self_param = p2;
                    break;
                }
            }
            const sp = self_param orelse
                return self.cgErr("E0901", ast.exprSpan(target), "codegen: spawn method '{s}' has no self parameter", .{f.decl.name});
            if (isPtrLike(sp.ty)) {
                const ptr_text = if (isPtrLike(r.ty)) r.text else if (r.lvalue) try self.fmt("&({s})", .{r.text}) else return self.cgErr("E0901", x.span, "codegen: spawn method receiver must be an lvalue borrow (M2-9a limitation)", .{});
                try fields.append(.{ .name = "self", .ty = sp.ty, .text = ptr_text });
            } else {
                const cv = try self.coerce(r, sp.ty);
                try self.consumeOwner(buf, r, sp.ty);
                try fields.append(.{ .name = "self", .ty = sp.ty, .text = cv.text });
            }
        }
        var arg_idx: usize = 0;
        for (f.params) |p2| {
            if (p2.is_self) continue;
            if (arg_idx >= call.args.len) {
                return self.cgErr("E0901", ast.exprSpan(target), "codegen: too few arguments for spawn target '{s}'", .{f.decl.name});
            }
            const raw_arg = try self.expr(buf, call.args[arg_idx], p2.ty);
            const cv = try self.coerce(raw_arg, p2.ty);
            try self.consumeOwner(buf, raw_arg, p2.ty);
            try fields.append(.{ .name = try self.fmt("a{d}", .{arg_idx}), .ty = p2.ty, .text = cv.text });
            arg_idx += 1;
        }
        if (arg_idx != call.args.len) {
            return self.cgErr("E0901", ast.exprSpan(target), "codegen: too many arguments for spawn target '{s}'", .{f.decl.name});
        }
        // Args struct typedef (a unit, so it precedes the function body).
        self.scope_seq += 1;
        const id = self.scope_seq;
        const args_ty = try self.fmt("z_spawn_args_{d}", .{id});
        var struct_code = Buf.init(self.alloc);
        try struct_code.writer().print("typedef struct {s} {{\n", .{args_ty});
        if (fields.items.len == 0) try struct_code.writer().print("  char _z_pad;\n", .{});
        for (fields.items) |fld| {
            try struct_code.writer().print("  {s};\n", .{try self.cDeclarator(fld.ty, fld.name)});
        }
        try struct_code.writer().print("}} {s};", .{args_ty});
        try self.addUnit(args_ty, try self.alloc.dupe(u8, struct_code.items));
        const thunk = try self.uniqueCName(try self.fmt("z_spawnthunk_{d}", .{id}));
        try self.protos.append(try self.fmt("static void* {s}(void*);", .{thunk}));
        // Thunk body: unwrap args, call the resolved C function, return error code.
        var call_text = Buf.init(self.alloc);
        try call_text.writer().print("{s}(", .{f.c_name});
        var first = true;
        if (f.is_method) {
            try call_text.writer().print("z_a->self", .{});
            first = false;
        }
        var ai: usize = 0;
        while (ai < arg_idx) : (ai += 1) {
            if (!first) try call_text.writer().print(", ", .{});
            try call_text.writer().print("z_a->a{d}", .{ai});
            first = false;
        }
        try call_text.writer().print(")", .{});
        var body = Buf.init(self.alloc);
        try body.writer().print("static void* {s}(void* z_p) {{\n", .{thunk});
        try body.writer().print("  {s}* z_a = ({s}*)z_p;\n", .{ args_ty, args_ty });
        if (isErrorUnion(f.ret)) {
            const inner = errInner(f.ret).?;
            if (isVoid(inner)) {
                const rc = try self.cType(f.ret);
                try body.writer().print("  {s} z_r = {s};\n", .{ rc, call_text.items });
                try body.writer().print("  return (void*)(uintptr_t)z_r.err;\n", .{});
            } else {
                const rc = try self.cType(f.ret);
                try body.writer().print("  {s} z_r = {s};\n", .{ rc, call_text.items });
                try body.writer().print("  return (void*)(uintptr_t)z_r.err;\n", .{});
            }
        } else if (isVoid(f.ret)) {
            try body.writer().print("  {s};\n  return (void*)0;\n", .{call_text.items});
        } else {
            try body.writer().print("  (void)({s});\n  return (void*)0;\n", .{call_text.items});
        }
        try body.writer().print("}}\n", .{});
        try self.bodies.append(try self.alloc.dupe(u8, body.items));
        // Parent side: evaluate arguments once, copy into the args block.
        const args_var = try self.tmp("z_spawnargs");
        if (fields.items.len == 0) {
            try self.line(buf, "{s} {s} = {{0}};", .{ args_ty, args_var });
        } else {
            var args_init = Buf.init(self.alloc);
            try args_init.writer().print("{s} {s} = {{", .{ args_ty, args_var });
            for (fields.items, 0..) |fld, i| {
                if (i != 0) try args_init.writer().print(", ", .{});
                try args_init.writer().print(".{s} = {s}", .{ fld.name, fld.text });
            }
            try args_init.writer().print("}};", .{});
            try self.line(buf, "{s}", .{args_init.items});
        }
        const sr = try self.tmp("z_sr");
        const is_detach = x.detach;
        if (is_detach) {
            try self.line(buf, "int {s} = zrt_detach_spawn({s}, &{s}, sizeof({s}));", .{ sr, thunk, args_var, args_ty });
        } else {
            if (self.scope_vars.items.len == 0) {
                return self.cgErr("E0710", x.span, "codegen: `spawn` outside `scope` (checker should report E0710)", .{});
            }
            const sc = self.scope_vars.items[self.scope_vars.items.len - 1];
            // Runtime reserved codes (THREAD_LIMIT/SPAWN_FAILED) are 32-bit
            // bit patterns; keep them as uint32_t for error propagation.
            try self.line(buf, "uint32_t {s} = (uint32_t)zrt_spawn({s}, {s}, &{s}, sizeof({s}));", .{ sr, sc, thunk, args_var, args_ty });
        }
        try self.line(buf, "if ({s} != 0) {{", .{sr});
        self.indent += 1;
        if (is_detach) {
            // detach has no scope to join and checker E0712 keeps it infallible;
            // a runtime spawn failure can only be reported by panicking.
            try self.line(buf, "zrt_panic(zstr_make((const uint8_t*)\"z: concurrency detach failed\", 29));", .{});
        } else {
            // RFC-0009: propagate the runtime error code (thread limit / spawn
            // failure) after cancelling + joining every active scope.
            try self.emitCleanupAndReturnCode(buf, sr);
        }
        self.indent -= 1;
        try self.line(buf, "}}", .{});
    }

    // =========================================================================
    // Statements
    // =========================================================================

    fn stmt(self: *Self, buf: *Buf, s: *const ast.Stmt, auto_try: bool) anyerror!void {
        const temporary_base = self.defer_stack.items.len;
        // §8.4.3.3: duplicate-check dedupe is scoped to one straight-line block.
        self.check_cache.clearRetainingCapacity();
        const z_ln = ast.stmtSpan(s).line;
        try self.emitLineDirective(buf, z_ln);
        if (self.opts.coverage) {
            if (self.covLineOf(self.cur_module_path, z_ln)) |cov_li| {
                try self.line(buf, "z_cov_lines[{d}]++;", .{cov_li});
            }
        }
        switch (s.*) {
            .spawn_stmt => |x| try self.spawnStmt(buf, x),
            .let_decl => |x| {
                const declared_ty: ?Ty = if (x.ty) |tr| try self.tyFromRef(tr) else null;
                var ty: Ty = declared_ty orelse Ty.unknown;
                var raw_ty: ?Ty = null;
                if (declared_ty) |dt| {
                    if (dt == .array) raw_ty = dt;
                }
                if (raw_ty == null) {
                    if (x.init) |init_e| {
                        if (init_e.* == .array_lit) {
                            if (init_e.array_lit.ty) |tr| {
                                const it = try self.tyFromRef(tr);
                                if (it == .array) raw_ty = it;
                            }
                        } else if (init_e.* == .comptime_block) {
                            if (self.program) |prog| {
                                if (prog.expr_types.get(init_e)) |tid| {
                                    const it = try self.tyFromTypeId(tid);
                                    if (it == .array) raw_ty = it;
                                }
                            }
                        }
                    }
                }
                const raw_local = raw_ty != null and self.arrayLocalCanBeRaw(s, x.name, raw_ty);
                if (raw_local) ty = raw_ty.?;
                // M3: an unannotated integer binding was inferred as the
                // smallest type holding its value (i32/i64/u64). Declare the
                // initializer with that type so C never narrows it; the `i32`
                // case keeps the old "no expectation" path unchanged.
                var infer_expect: ?Ty = null;
                if (declared_ty == null and raw_ty == null) {
                    if (x.init) |init_e| {
                        if (self.inferInitIntTy(init_e)) |it| {
                            if (!(it == .int and it.int.bits == 32 and it.int.signed)) infer_expect = it;
                        }
                    }
                }
                var initv: ?Val = null;
                if (x.init) |init_e| {
                    if (raw_local and (init_e.* == .array_lit or init_e.* == .comptime_block)) self.raw_array_init = true;
                    initv = try self.expr(buf, init_e, declared_ty orelse raw_ty orelse infer_expect);
                    self.raw_array_init = false;
                    if (isUnknown(ty)) ty = initv.?.ty;
                    try self.consumeOwner(buf, initv.?, ty);
                }
                if (std.mem.eql(u8, x.name, "_") or isVoid(ty)) {
                    // `let _ = expr;` (wildcard, any type) and void-typed
                    // temporaries (`catch`/`try` on !void) have no C variable:
                    // evaluate for side effects only (no `void x`/redefinition).
                    if (initv) |v| {
                        try self.line(buf, "(void)({s});", .{v.text});
                    } else {
                        try self.line(buf, "(void)0;", .{});
                    }
                } else {
                    const cname = try self.cIdent(x.name);
                    if (raw_local and ty == .array and initv != null) {
                        const arr = ty.array;
                        // Declarator-based name so function-pointer elements get
                        // `ret (*name[N])(args)` instead of an invalid prefix.
                        const arr_name = try self.fmt("{s}[{d}]", .{ cname, arr.len });
                        const arr_decl = try self.cDeclarator(arr.elem.*, arr_name);
                        try self.line(buf, "{s} = {s};", .{ arr_decl, initv.?.text });
                    } else {
                        const cdecl = try self.cDeclarator(ty, cname);
                        if (initv) |v| {
                            const cv = try self.coerce(v, ty);
                            try self.line(buf, "{s} = {s};", .{ cdecl, cv.text });
                        } else {
                            try self.line(buf, "{s} = {{0}};", .{cdecl});
                        }
                    }
                    // Unused locals are reported by `z lint` (L0003); do not leak
                    // that into the generated C's warning stream.
                    try self.line(buf, "(void){s};", .{cname});
                    try self.registerLocal(x.name, cname, ty, x.is_var);
                    if (raw_local and ty == .array) {
                        if (self.scopes.items.len != 0) {
                            const top = &self.scopes.items[self.scopes.items.len - 1];
                            if (top.getPtr(x.name)) |loc| loc.raw_array = true;
                        }
                    }
                    try self.trackOwnedLocal(buf, x.name, cname, ty);
                    if (initv) |v| {
                        if (v.rmin) |lo| if (v.rmax) |hi| self.setLocalRange(x.name, lo, hi);
                        if (v.field_ranges) |fm| {
                            if (self.scopes.items.len != 0) {
                                const top = &self.scopes.items[self.scopes.items.len - 1];
                                if (top.getPtr(x.name)) |loc| loc.field_ranges = fm;
                            }
                        }
                    }
                    if (x.init) |init_e| {
                        const base = self.lenBaseOf(init_e);
                        self.setLocalLenBase(x.name, base);
                        if (base) |_| {
                            if (self.scopes.items.len != 0) {
                                const top = &self.scopes.items[self.scopes.items.len - 1];
                                if (top.getPtr(x.name)) |loc| {
                                    // Resolve the length count if the base AST is available.
                                    switch (init_e.*) {
                                        .builtin => |b| if (b.args.len == 1) {
                                            loc.len_count = self.collectionLenOf(b.args[0]);
                                        },
                                        .field => |f| loc.len_count = self.collectionLenOf(f.obj),
                                        else => {},
                                    }
                                }
                            }
                        }
                    }
                }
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
                const root = self.rootLocalName(x.target);
                if (root) |nm| self.invalidateGuardFacts(nm);
                if (x.op == .assign) {
                    try self.consumeOwner(buf, raw_val, target.ty);
                    if (x.target.* == .ident) {
                        if (self.localPtr(x.target.ident.name)) |loc| {
                            if (loc.owner_flag) |flag| {
                                try self.line(buf, "if ({s}) {{", .{flag});
                                self.indent += 1;
                                try self.emitDestroyCode(buf, loc.ty, loc.cname, loc.raw_array);
                                self.indent -= 1;
                                try self.line(buf, "}}", .{});
                            }
                        }
                    }
                    try self.line(buf, "{s} = {s};", .{ target.text, val.text });
                    if (x.target.* == .ident) {
                        if (target.owner_flag) |flag| try self.line(buf, "{s} = true;", .{flag});
                    }
                    if (root) |nm| {
                        const direct = switch (x.target.*) {
                            .ident => true,
                            else => false,
                        };
                        if (direct and self.loop_depth == 0) {
                            if (val.rmin) |lo| if (val.rmax) |hi| self.setLocalRange(nm, lo, hi) else self.clearLocalRange(nm);
                        } else {
                            // Field/element write invalidates aggregate range facts.
                            self.clearLocalRange(nm);
                        }
                    }
                } else {
                    const tname: ?[]const u8 = switch (x.target.*) {
                        .ident => |id| id.name,
                        else => null,
                    };
                    try self.compoundAssign(buf, target, x.op, val, tname);
                    if (root) |nm| {
                        const direct = switch (x.target.*) {
                            .ident => true,
                            else => false,
                        };
                        if (!direct) self.clearLocalRange(nm);
                    }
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
                    try self.consumeOwner(buf, v, v.ty);
                    try self.emitReturnValue(buf, v);
                } else {
                    try self.emitDefersAll(buf);
                    switch (self.fn_ret) {
                        .error_union => |inner| {
                            const rc = try self.cType(self.fn_ret);
                            if (isVoid(inner.*)) {
                                try self.line(buf, "return ({s}){{0}};", .{rc});
                            } else {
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
                // §8.4.3.4: prove the induction range *before* lowering the
                // condition, so condition-side accesses (`a[j-1] > key`) are
                // covered as well as body accesses.
                const induction = self.analyzeWhileInduction(x.cond, x.body);
                if (induction) |ctx| try self.loop_indices.append(ctx);
                // §8.4.3.2/4: widen field ranges for values mutated in the loop
                // to a fixed point that covers all iterations.
                if (induction != null) try self.refineLoopInvariants(x.body);
                // §8.4.3.4 LICM-lite: hoist invariant collection lengths.
                const hoist_save = self.len_hoists.items.len;
                try self.hoistLoopLengths(buf, x.cond, x.body);
                // §8.4.3.1: condition facts hold in the loop body (and for the
                // right-hand conjuncts of an `and` condition).
                const gsave = self.guard_facts.items.len;
                try self.addGuardFacts(x.cond);
                var cb = Buf.init(self.alloc);
                const cv = try self.expr(&cb, x.cond, Ty.bool_);
                if (self.opts.coverage) {
                    try self.line(buf, "while (1) {{", .{});
                    self.indent += 1;
                    try self.raw(buf, cb.items);
                    const bt = try self.covBranchCond(buf, self.cur_module_path, z_ln, cv.text);
                    try self.line(buf, "if (!({s})) break;", .{bt});
                    self.indent -= 1;
                } else if (cb.items.len == 0) {
                    try self.line(buf, "while ({s}) {{", .{cv.text});
                } else {
                    try self.line(buf, "while (1) {{", .{});
                    self.indent += 1;
                    try self.raw(buf, cb.items);
                    try self.line(buf, "if (!({s})) break;", .{cv.text});
                    self.indent -= 1;
                }
                self.indent += 1;
                self.loop_depth += 1;
                try self.loop_bases.append(self.defer_stack.items.len);
                try self.blockScoped(buf, x.body, null, auto_try, null);
                _ = self.loop_bases.pop();
                self.loop_depth -= 1;
                self.indent -= 1;
                self.truncateGuardFacts(gsave);
                while (self.len_hoists.items.len > hoist_save) _ = self.len_hoists.pop();
                if (induction != null) _ = self.loop_indices.pop();
                try self.line(buf, "}}", .{});
            },
            .for_stmt => |x| try self.forStmt(buf, x.binding, x.iter, x.body, auto_try, ast.stmtSpan(s).line),
            .block_stmt => |x| try self.blockScoped(buf, x.block, null, auto_try, null),
        }
        try self.finishTemporaries(buf, temporary_base);
    }

    fn compoundAssign(self: *Self, buf: *Buf, target: Val, op: ast.AssignOp, val: Val, target_name: ?[]const u8) !void {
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
                self.countCheck();
                try self.line(buf, "{s} = zrt_{s}_{s}({s}, (uint32_t)({s}));", .{ target.text, base, sfx, target.text, val.text });
                return;
            }
        }
        if ((op == .add or op == .sub) and isIntLike(target.ty)) {
            if (target.rmin != null and target.rmax != null and val.rmin != null and val.rmax != null and val.range_stable) {
                const tlo = target.rmin.?;
                const thi = target.rmax.?;
                var lo: i128 = undefined;
                var hi: i128 = undefined;
                if (op == .add) {
                    lo = tlo;
                    hi = thi;
                    const a = @addWithOverflow(tlo, val.rmin.?);
                    const b = @addWithOverflow(thi, val.rmax.?);
                    if (a[1] == 0 and b[1] == 0) {
                        lo = a[0];
                        hi = b[0];
                    }
                } else {
                    const a = @subWithOverflow(tlo, val.rmax.?);
                    const b = @subWithOverflow(thi, val.rmin.?);
                    if (a[1] == 0 and b[1] == 0) {
                        lo = a[0];
                        hi = b[0];
                    }
                }
                // Repeated execution inside a loop: grow the range only in the
                // direction the operation can actually move it (a positive `+=`
                // can only increase the upper bound). Without a provable
                // iteration count growth is unbounded -> keep the runtime check
                // (§8.4.4: never drop a real check).
                var fits = self.loop_depth == 0;
                var iterations: ?i128 = null;
                if (target_name) |nm| {
                    if (self.inductionRange(nm) != null) {
                        if (self.enclosingLoopBound()) |n| iterations = @intCast(n);
                    } else if (self.localDeclDepth(nm)) |dd| {
                        // §8.4.3.2 M2-16: an accumulator declared inside an
                        // outer loop is re-initialized per outer iteration, so
                        // only loops entered after its declaration multiply
                        // the growth bound (`sum` inside `k` loop + inner `i`
                        // loop: use i-count, not k*i).
                        iterations = self.loopIterationsSince(dd);
                    } else {
                        iterations = self.allLoopsIterations();
                    }
                } else {
                    iterations = self.allLoopsIterations();
                }
                if (iterations) |n128| {
                    fits = true;
                    const vlo = if (op == .add) val.rmin.? else -val.rmax.?;
                    const vhi = if (op == .add) val.rmax.? else -val.rmin.?;
                    const dlo = @mulWithOverflow(n128, @min(vlo, @as(i128, 0)));
                    const dhi = @mulWithOverflow(n128, @max(vhi, @as(i128, 0)));
                    if (dlo[1] != 0 or dhi[1] != 0) {
                        fits = false;
                    } else {
                        const l2 = @addWithOverflow(lo, dlo[0]);
                        const h2 = @addWithOverflow(hi, dhi[0]);
                        if (l2[1] != 0 or h2[1] != 0) {
                            fits = false;
                        } else {
                            lo = l2[0];
                            hi = h2[0];
                        }
                    }
                }
                if (fits and rangeFits(target.ty, lo, hi)) {
                    const o: []const u8 = if (op == .add) "+=" else "-=";
                    try self.line(buf, "{s} {s} {s};", .{ target.text, o, val.text });
                    var is_induction = false;
                    if (target_name) |nm| {
                        if (self.inductionRange(nm) != null) is_induction = true;
                        self.setLocalRange(nm, lo, hi);
                    }
                    if (is_induction) self.countElimIter() else self.countElimConst();
                    return;
                }
                if (target_name) |nm| self.clearLocalRange(nm);
            }
        }
        if (op == .add or op == .sub or op == .mul or op == .div or op == .mod) {
            if (isIntLike(target.ty)) {
                const sfx = try self.intSuffix(target.ty);
                if (!std.mem.eql(u8, base, "rem")) self.countCheck();
                try self.line(buf, "{s} = zrt_{s}_{s}({s}, {s});", .{ target.text, base, sfx, target.text, val.text });
                if (target_name) |nm| self.clearLocalRange(nm);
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

    fn forStmt(self: *Self, buf: *Buf, binding: []const u8, iter: *const ast.Expr, body: *const ast.Block, auto_try: bool, ln: u32) !void {
        self.loop_depth += 1;
        defer self.loop_depth -= 1;
        // §8.4.3.1: the generated `for (i = 0; i < len; i++)` bump is the only
        // bounds argument needed; per-element accesses on the same base are
        // outside the checked path by construction.
        self.countElimIter();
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
                if (self.opts.coverage) {
                    if (self.covBranchOf(self.cur_module_path, ln)) |cov_bi| {
                        try self.line(buf, "z_cov_br_total[{d}]++;", .{cov_bi});
                        try self.line(buf, "z_cov_br_true[{d}]++;", .{cov_bi});
                    }
                }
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
                if (self.opts.coverage) {
                    if (self.covBranchOf(self.cur_module_path, ln)) |cov_bi| {
                        try self.line(buf, "z_cov_br_total[{d}]++;", .{cov_bi});
                        try self.line(buf, "z_cov_br_true[{d}]++;", .{cov_bi});
                    }
                }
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
                if (self.opts.coverage) {
                    if (self.covBranchOf(self.cur_module_path, ln)) |cov_bi| {
                        try self.line(buf, "z_cov_br_total[{d}]++;", .{cov_bi});
                        try self.line(buf, "z_cov_br_true[{d}]++;", .{cov_bi});
                    }
                }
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
                    const rc = try self.cType(self.fn_ret);
                    const t = try self.tmp("z_rv");
                    try self.line(buf, "{s} {s} = {{0}};", .{ rc, t });
                    try self.line(buf, "{s}.err = {s};", .{ t, v.text });
                    if (v.err_payload) |payload| {
                        if (v.err_payload_ty) |pty| {
                            try self.line(buf, "memcpy({s}.z_payload, &({s}), sizeof({s}));", .{ t, payload, try self.cType(pty) });
                        } else {
                            try self.line(buf, "memcpy({s}.z_payload, {s}, 16);", .{ t, payload });
                        }
                    }
                    try self.emitDefersAll(buf);
                    try self.line(buf, "return {s};", .{t});
                    return;
                }
                if (isVoid(inner.*)) {
                    try self.line(buf, "(void)({s});", .{v.text});
                    try self.emitDefersAll(buf);
                    const rc = try self.cType(self.fn_ret);
                    try self.line(buf, "return ({s}){{0}};", .{rc});
                    return;
                }
                const ic = try self.cType(inner.*);
                const cv = try self.coerce(v, inner.*);
                const t = try self.tmp("z_rv");
                try self.line(buf, "{s} {s} = {s};", .{ ic, t, cv.text });
                try self.emitDefersAll(buf);
                const rc = try self.cType(self.fn_ret);
                try self.line(buf, "return ({s}){{ .err = 0, .z_payload = {{0}}, .val = {s} }};", .{ rc, t });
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
                const cv = try self.coerce(v, inner);
                const ic = try self.cType(inner);
                const ti = try self.tmp("z_rvi");
                try self.line(buf, "{s} {s} = {s};", .{ ic, ti, cv.text });
                try self.emitDefersAll(buf);
                try self.line(buf, "return ({s}){{ .has = true, .val = {s} }};", .{ rc, ti });
            },
            else => {
                const cv = try self.coerce(v, self.fn_ret);
                const t = try self.tmp("z_rv");
                // `cDeclarator`, not `cType`: a function-typed return value is
                // spelled `T (*t)(args)` here, never the abstract `T (*)(args)`.
                try self.line(buf, "{s} = {s};", .{ try self.cDeclarator(self.fn_ret, t), cv.text });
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
            if (entry.kind == .scope) continue; // normal scope end handled explicitly
            try self.line(buf, "{{", .{});
            try self.raw(buf, entry.code);
            try self.line(buf, "}}", .{});
        }
    }

    /// Raw `return <err>` without emitting defers (cleanup already emitted).
    fn rawReturnErr(self: *Self, buf: *Buf, code_text: []const u8) !void {
        switch (self.fn_ret) {
            .error_union => |inner| {
                const rc = try self.cType(self.fn_ret);
                if (isVoid(inner.*)) {
                    try self.line(buf, "return ({s}){{ .err = {s}, .z_payload = {{0}} }};", .{ rc, code_text });
                } else {
                    const zi = self.zeroInitText(inner.*);
                    try self.line(buf, "return ({s}){{ .err = {s}, .z_payload = {{0}}, .val = {s} }};", .{ rc, code_text, zi });
                }
            },
            else => {
                // Checker E0711 rejects fallible spawns in non-fallible functions;
                // reaching this path is a runtime limitation (e.g. thread limit).
                try self.line(buf, "zrt_panic(zstr_make((const uint8_t*)\"z: unhandled scope error\", 25));", .{});
            },
        }
    }

    /// Emit cleanup for entries strictly below `from_excl` (down to `stop`),
    /// used while propagating an error out of a scope: cancel outer scopes when
    /// requested, then run their defers and join them (secondary errors ignored;
    /// the first error already wins).
    fn emitCleanupBelow(self: *Self, buf: *Buf, stop: usize, from_excl: usize, cancel: bool) !void {
        if (cancel) {
            var c = from_excl;
            while (c > stop) {
                c -= 1;
                const e = self.defer_stack.items[c];
                if (e.kind == .scope) try self.line(buf, "zrt_scope_cancel({s});", .{e.scope_var});
            }
        }
        var i = from_excl;
        while (i > stop) {
            i -= 1;
            const entry = self.defer_stack.items[i];
            if (entry.kind == .scope) {
                if (!cancel) {
                    try self.line(buf, "(void)zrt_scope_leave({s});", .{entry.scope_var});
                } else {
                    try self.line(buf, "(void)zrt_scope_leave({s});", .{entry.scope_var});
                }
            } else {
                try self.line(buf, "{{", .{});
                try self.raw(buf, entry.code);
                try self.line(buf, "}}", .{});
            }
        }
    }

    /// Early exit: cancel every scope being left *before* running any defer
    /// (RFC-0009 §10.1.2.4), then unwind defers/joins. A child error overrides
    /// the pending return (first error wins).
    fn emitEarlyDefersTo(self: *Self, buf: *Buf, base: usize) !void {
        var c = self.defer_stack.items.len;
        while (c > base) {
            c -= 1;
            const e = self.defer_stack.items[c];
            if (e.kind == .scope) try self.line(buf, "zrt_scope_cancel({s});", .{e.scope_var});
        }
        var i = self.defer_stack.items.len;
        while (i > base) {
            i -= 1;
            const entry = self.defer_stack.items[i];
            if (entry.kind == .scope) {
                const t = try self.tmp("z_serr");
                try self.line(buf, "uint32_t {s} = (uint32_t)zrt_scope_leave({s});", .{ t, entry.scope_var });
                try self.line(buf, "if ({s} != 0u) {{", .{t});
                self.indent += 1;
                try self.emitCleanupBelow(buf, base, i, false);
                try self.rawReturnErr(buf, t);
                self.indent -= 1;
                try self.line(buf, "}}", .{});
            } else {
                try self.line(buf, "{{", .{});
                try self.raw(buf, entry.code);
                try self.line(buf, "}}", .{});
            }
        }
    }

    fn emitDefersAll(self: *Self, buf: *Buf) !void {
        try self.emitEarlyDefersTo(buf, 0);
    }

    /// RFC-0009: unwinding for an immediate runtime error code (e.g. spawn
    /// failure): cancel every active scope, run defers/joins, then return the
    /// code (panic for non-fallible functions; checker E0711 keeps this rare).
    fn emitCleanupAndReturnCode(self: *Self, buf: *Buf, code_text: []const u8) !void {
        var i = self.defer_stack.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.defer_stack.items[i];
            if (e.kind == .scope) try self.line(buf, "zrt_scope_cancel({s});", .{e.scope_var});
        }
        i = self.defer_stack.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.defer_stack.items[i];
            if (e.kind == .scope) {
                try self.line(buf, "(void)zrt_scope_leave({s});", .{e.scope_var});
            } else {
                try self.line(buf, "{{", .{});
                try self.raw(buf, e.code);
                try self.line(buf, "}}", .{});
            }
        }
        try self.rawReturnErr(buf, code_text);
    }

    fn emitDefersLoop(self: *Self, buf: *Buf) !void {
        const base: usize = if (self.loop_bases.items.len != 0)
            self.loop_bases.items[self.loop_bases.items.len - 1]
        else
            0;
        try self.emitEarlyDefersTo(buf, base);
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
        try self.line(&buf, "{s} {{", .{try self.cFnSignature(f.ret, f.c_name, params)});
        for (f.params) |p| {
            try self.registerLocal(p.name, p.cname, p.ty, false);
            try self.trackOwnedLocal(&buf, p.name, p.cname, p.ty);
            // Unused parameters are a user-code concern (checker/lint); do not
            // leak -Wunused-parameter into the generated C's warning stream.
            try self.line(&buf, "(void){s};", .{p.cname});
        }
        if (self.opts.coverage) {
            if (self.cov_index.get(f.c_name)) |cov_i| {
                try self.line(&buf, "z_cov_counts[{d}]++;", .{cov_i});
            }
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
            try self.consumeOwner(&buf, v, v.ty);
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
                    try self.line(&buf, "return ({s}){{0}};", .{retc});
                } else {
                    try self.line(&buf, "return ({s}){{0}};", .{retc});
                }
            },
            else => |ret_ty| switch (ret_ty) {
                // A compound literal cannot have function type; `0` is the null
                // pointer constant, valid for any pointer return type.
                .func => try self.line(&buf, "return 0;", .{}),
                else => try self.line(&buf, "return ({s}){{0}};", .{retc}),
            },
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

    // -- M3-3 §19.1: fuzz / diff_test / fixture hooks -------------------------

    fn testParamKind(t: Ty) u8 {
        return switch (t) {
            .int => |it| blk: {
                if (it.alias) |a| {
                    if (std.mem.eql(u8, a, "usize")) break :blk 2;
                }
                if (it.bits == 64 and it.signed) break :blk 1;
                break :blk 0;
            },
            .str => 3,
            else => 0,
        };
    }

    fn emitFixtureCall(self: *Self, w: anytype, m: *const ModuleInput, name: []const u8) !bool {
        const fi = self.resolveModuleFn(m.name, name) orelse return false;
        if (fi.params.len != 0 or fi.ret != .void) return false;
        try w.print("  {s}();\n", .{fi.c_name});
        return true;
    }

    fn emitFuzzTest(self: *Self, w: anytype, fd: *const ast.FnDecl, info: FnInfo) !void {
        const nm = try self.cStringLiteral(fd.name);
        if (info.ret != .void or info.params.len > 1 or (info.params.len == 1 and testParamKind(info.params[0].ty) == 0)) {
            try w.print("  printf(\"FAIL %s (fuzz requires void return and 0/1 arg of i64|usize|str)\\n\", {s}); z_failed++;\n", .{nm});
            return;
        }
        const kind: u8 = if (info.params.len == 0) 0 else testParamKind(info.params[0].ty);
        const seed = self.opts.test_seed;
        try w.writeAll("  {\n");
        try w.print("    uint64_t z_rng = z_test_rand(&z_seed_state) ^ UINT64_C(0x9e3779b97f4a7c15);\n", .{});
        try w.writeAll("    int z_ffail = 0;\n");
        try w.print("    for (uint32_t z_iter = 0; z_iter < {d}u; z_iter++) {{\n", .{self.opts.test_fuzz_iters});
        try w.writeAll("      uint64_t z_rand = z_test_rand(&z_rng);\n");
        var argbuf = Buf.init(self.alloc);
        const aw = argbuf.writer();
        switch (kind) {
            1 => try aw.writeAll("(int64_t)z_rand"),
            2 => try aw.writeAll("(size_t)z_rand"),
            3 => {
                try aw.writeAll("(zstr){z_sbuf, z_slen}");
            },
            else => {},
        }
        if (kind == 1) {
            try w.writeAll("      int64_t z_p0 = (int64_t)z_rand;\n");
        } else if (kind == 2) {
            try w.writeAll("      size_t z_p0 = (size_t)z_rand;\n");
        } else if (kind == 3) {
            try w.writeAll("      uint8_t z_sbuf[32]; size_t z_slen = (size_t)(z_rand % 33u);\n");
            try w.writeAll("      for (size_t z_j = 0; z_j < z_slen; z_j++) z_sbuf[z_j] = (uint8_t)(97 + (z_test_rand(&z_rng) % 26u));\n");
        }
        try w.writeAll("      zrt_flush();\n      pid_t z_pid = fork();\n      if (z_pid == 0) {\n");
        try w.print("        {s}(", .{info.c_name});
        if (kind == 1 or kind == 2) {
            try w.writeAll("z_p0");
        } else if (kind == 3) {
            try w.writeAll("(zstr){z_sbuf, z_slen}");
        }
        try w.writeAll(");\n        _exit(0);\n      }\n");
        try w.writeAll("      int z_st = 0; waitpid(z_pid, &z_st, 0);\n");
        try w.writeAll("      if (!WIFEXITED(z_st) || WEXITSTATUS(z_st) != 0) {\n");
        if (kind == 1) {
            try w.print("        printf(\"FAIL %s (fuzz input: x=%lld, seed=%llu, iter=%u)\\n\", {s}, (long long)z_p0, (unsigned long long){d}ull, z_iter);\n", .{ nm, seed });
        } else if (kind == 2) {
            try w.print("        printf(\"FAIL %s (fuzz input: x=%zu, seed=%llu, iter=%u)\\n\", {s}, z_p0, (unsigned long long){d}ull, z_iter);\n", .{ nm, seed });
        } else if (kind == 3) {
            try w.print("        printf(\"FAIL %s (fuzz input: s=\\\"%.*s\\\", seed=%llu, iter=%u)\\n\", {s}, (int)z_slen, (const char*)z_sbuf, (unsigned long long){d}ull, z_iter);\n", .{ nm, seed });
        } else {
            try w.print("        printf(\"FAIL %s (fuzz input: <no args>, seed=%llu, iter=%u)\\n\", {s}, (unsigned long long){d}ull, z_iter);\n", .{ nm, seed });
        }
        try w.writeAll("        z_failed++; z_ffail = 1; break;\n      }\n    }\n");
        try w.print("    if (!z_ffail) {{ printf(\"ok   %s (fuzz)\\n\", {s}); z_passed++; }}\n  }}\n", .{nm});
    }

    fn emitDiffTest(self: *Self, w: anytype, m: *const ModuleInput, fd: *const ast.FnDecl, info: FnInfo) !void {
        const nm = try self.cStringLiteral(fd.name);
        const ref_name = try self.fmt("{s}_ref", .{fd.name});
        const ref = self.resolveModuleFn(m.name, ref_name) orelse {
            try w.print("  printf(\"FAIL %s (diff_test reference not found)\\n\", {s}); z_failed++;\n", .{nm});
            return;
        };
        const comparable = switch (info.ret) {
            .str, .bool_, .char_, .int, .float => true,
            else => false,
        };
        if (!comparable or info.params.len > 1 or ref.params.len != info.params.len or
            (info.params.len == 1 and (testParamKind(info.params[0].ty) == 0 or testParamKind(ref.params[0].ty) == 0)))
        {
            try w.print("  printf(\"FAIL %s (diff_test requires comparable ret and matching 0/1 arg)\\n\", {s}); z_failed++;\n", .{nm});
            return;
        }
        const kind: u8 = if (info.params.len == 0) 0 else testParamKind(info.params[0].ty);
        try w.writeAll("  {\n    uint64_t z_rng = z_test_rand(&z_seed_state) ^ UINT64_C(0x9e3779b97f4a7c15);\n");
        try w.writeAll("    int z_dfail = 0;\n");
        try w.print("    for (uint32_t z_iter = 0; z_iter < {d}u; z_iter++) {{\n", .{self.opts.test_fuzz_iters});
        try w.writeAll("      uint64_t z_rand = z_test_rand(&z_rng);\n");
        if (kind == 1) {
            try w.writeAll("      int64_t z_p0 = (int64_t)z_rand;\n");
        } else if (kind == 2) {
            try w.writeAll("      size_t z_p0 = (size_t)z_rand;\n");
        } else if (kind == 3) {
            try w.writeAll("      uint8_t z_sbuf[32]; size_t z_slen = (size_t)(z_rand % 33u);\n");
            try w.writeAll("      for (size_t z_j = 0; z_j < z_slen; z_j++) z_sbuf[z_j] = (uint8_t)(97 + (z_test_rand(&z_rng) % 26u));\n");
        }
        const call_args: []const u8 = switch (kind) {
            1, 2 => "z_p0",
            3 => "(zstr){z_sbuf, z_slen}",
            else => "",
        };
        const cc = if (info.ret == .str) "zstr" else try self.cType(info.ret);
        try w.print("      {s} z_exp = {s}({s}); {s} z_act = {s}({s});\n", .{ cc, ref.c_name, call_args, cc, info.c_name, call_args });
        if (info.ret == .str) {
            try w.writeAll("      if (!zrt_str_eq(z_exp, z_act)) {\n");
        } else {
            try w.writeAll("      if (z_exp != z_act) {\n");
        }
        try w.writeAll("        printf(\"FAIL %s (diff input");
        if (kind == 3) try w.writeAll(": s=\\\"%.*s\\\"") else if (kind == 2) try w.writeAll(": x=%zu") else if (kind == 1) try w.writeAll(": x=%lld") else try w.writeAll(": <no args>");
        if (info.ret == .str) {
            try w.writeAll(", expected=\\\"%.*s\\\", actual=\\\"%.*s\\\")\\n\", ");
        } else {
            try w.writeAll(", expected=%lld, actual=%lld)\\n\", ");
        }
        try w.print("{s}", .{nm});
        if (kind == 3) try w.writeAll(", (int)z_slen, (const char*)z_sbuf") else if (kind == 2) try w.writeAll(", z_p0") else if (kind == 1) try w.writeAll(", (long long)z_p0");
        if (info.ret == .str) {
            try w.writeAll(", (int)z_exp.len, (const char*)z_exp.ptr, (int)z_act.len, (const char*)z_act.ptr");
        } else {
            try w.writeAll(", (long long)z_exp, (long long)z_act");
        }
        try w.writeAll("); z_failed++; z_dfail = 1; break;\n      }\n");
        try w.writeAll("    }\n");
        try w.print("    if (!z_dfail) {{ printf(\"ok   %s (diff)\\n\", {s}); z_passed++; }}\n  }}\n", .{nm});
    }

    fn genEntryPoint(self: *Self) !void {
        const w = self.output.writer();
        try self.output.appendSlice("\n/* ---- entry point ---- */\n");
        try self.emitErrorRegistration(w);
        const reg = self.error_list.items.len != 0;
        if (self.opts.test_mode) {
            var has_fuzz = false;
            var has_diff = false;
            for (self.opts.modules[0].file.items) |it| {
                switch (it) {
                    .fn_decl => |f| {
                        if (f.hasAttr("fuzz")) has_fuzz = true;
                        if (f.hasAttr("diff_test")) has_diff = true;
                    },
                    else => {},
                }
            }
            if (has_fuzz or has_diff) {
                try w.writeAll("#include <unistd.h>\n#include <sys/wait.h>\n");
                try w.writeAll("static uint64_t z_test_rand(uint64_t *s) { uint64_t x = *s; x ^= x << 13; x ^= x >> 7; x ^= x << 17; *s = x; return x; }\n");
            }
            // RFC-0014: capture process args for std.process (`zrt_set_args`).
            try w.writeAll("void zrt_set_args(int argc, char **argv);\n");
            try w.writeAll("int main(int argc, char **argv) {\n");
            try w.writeAll("  zrt_set_args(argc, argv);\n");
            if (self.opts.coverage and self.cov_emitted) try w.writeAll("  atexit(z_cov_dump);\n");
            if (reg) try w.writeAll("  zrt_register_errors(z_error_table, sizeof(z_error_table) / sizeof(z_error_table[0]));\n");
            if (self.opts.test_bench) {
                try w.writeAll("  int z_failed = 0;\n  int z_benches = 0;\n");
            } else {
                try w.writeAll("  int z_passed = 0;\n  int z_failed = 0;\n  int z_skipped = 0;\n");
            }
            if (has_fuzz or has_diff) {
                try w.print("  uint64_t z_seed_state = {d}ull;\n", .{self.opts.test_seed});
            }
            _ = try self.emitFixtureCall(w, &self.opts.modules[0], "before_all");
            const filter = self.opts.test_filter;
            for (self.opts.modules[0..1]) |m| {
                for (m.file.items) |item| {
                    const fd = switch (item) {
                        .fn_decl => |x| x,
                        else => continue,
                    };
                    const is_test = fd.hasAttr("test") or fd.hasAttr("should_panic");
                    const is_bench = fd.hasAttr("bench");
                    const is_fuzz = fd.hasAttr("fuzz");
                    const is_diff = fd.hasAttr("diff_test");
                    if (filter) |needle| {
                        if (std.mem.indexOf(u8, fd.name, needle) == null) continue;
                    }
                    if (self.opts.test_fuzz and !is_fuzz) continue;
                    if (self.opts.test_diff and !is_diff) continue;
                    const info = self.resolveModuleFn(m.name, fd.name) orelse continue;
                    if (is_fuzz) {
                        _ = try self.emitFixtureCall(w, &m, "before_each");
                        try self.emitFuzzTest(w, fd, info.*);
                        _ = try self.emitFixtureCall(w, &m, "after_each");
                        continue;
                    }
                    if (is_diff) {
                        _ = try self.emitFixtureCall(w, &m, "before_each");
                        try self.emitDiffTest(w, &m, fd, info.*);
                        _ = try self.emitFixtureCall(w, &m, "after_each");
                        continue;
                    }
                    const nm = try self.cStringLiteral(fd.name);
                    if (self.opts.test_bench) {
                        // `z test --bench`: only #[bench] functions (functions that
                        // also carry #[test] keep test priority per RFC-0013).
                        if (!is_bench or is_test) continue;
                        const cc = try self.cType(info.ret);
                        // Bench functions must take no parameters.
                        const bench_ok = info.params.len == 0;
                        if (!bench_ok) {
                            try w.print("  printf(\"FAIL %s (bench function must take no parameters)\\n\", {s}); z_failed++;\n", .{nm});
                            continue;
                        }
                        _ = cc;
                        try w.writeAll("  {\n");
                        try w.writeAll("    for (int z_w = 0; z_w < 100; z_w++) { (void)");
                        try w.print("{s}(); }}\n", .{info.c_name});
                        try w.writeAll("    uint64_t z_bstart = zrt_now_ns();\n");
                        try w.print("    for (uint32_t z_i = 0; z_i < {d}u; z_i++) {{ (void){s}(); }}\n", .{ self.opts.test_iters, info.c_name });
                        try w.writeAll("    uint64_t z_bend = zrt_now_ns();\n");
                        try w.writeAll("    double z_ns = (double)(z_bend - z_bstart) / (double)");
                        try w.print("{d}u;\n", .{self.opts.test_iters});
                        try w.print("    printf(\"bench %s %.3f ns/op\\n\", {s}, z_ns); z_benches++;\n", .{nm});
                        try w.writeAll("  }\n");
                        continue;
                    }
                    if (!is_test) {
                        if (is_bench) {
                            // Default `z test` does not execute benches (RFC-0013).
                            try w.print("  printf(\"skip %s\\n\", {s}); z_skipped++;\n", .{nm});
                        }
                        continue;
                    }
                    if (fd.hasAttr("ignore")) {
                        try w.print("  printf(\"skip %s\\n\", {s}); z_skipped++;\n", .{nm});
                        continue;
                    }
                    _ = try self.emitFixtureCall(w, &m, "before_each");
                    if (fd.hasAttr("should_panic")) {
                        switch (info.ret) {
                            .error_union => |inner| {
                                const cc2 = try self.cType(info.ret);
                                if (isVoid(inner.*)) {
                                    try w.print("  {{ {s} z_r = {s}(); if (z_r.err != 0u) {{ printf(\"ok   %s (expected error)\\n\", {s}); z_passed++; }} else {{ printf(\"FAIL %s (expected error, returned normally)\\n\", {s}); z_failed++; }} }}\n", .{ cc2, info.c_name, nm, nm });
                                } else {
                                    try w.print("  {{ {s} z_r = {s}(); if (z_r.err != 0u) {{ printf(\"ok   %s (expected error)\\n\", {s}); z_passed++; }} else {{ printf(\"FAIL %s (expected error, returned normally)\\n\", {s}); z_failed++; }} }}\n", .{ cc2, info.c_name, nm, nm });
                                }
                            },
                            else => {
                                try w.print("  printf(\"FAIL %s (should_panic requires a fallible return type)\\n\", {s}); z_failed++;\n", .{nm});
                            },
                        }
                        _ = try self.emitFixtureCall(w, &m, "after_each");
                        continue;
                    }
                    switch (info.ret) {
                        .void => {
                            try w.print("  {s}(); printf(\"ok   %s\\n\", {s}); z_passed++;\n", .{ info.c_name, nm });
                        },
                        .error_union => |inner| {
                            const cc2 = try self.cType(info.ret);
                            if (isVoid(inner.*)) {
                                try w.print("  {{ {s} z_r = {s}(); if (z_r.err != 0u) {{ printf(\"FAIL %s (error %s)\\n\", {s}, zrt_error_name(z_r.err)); z_failed++; }} else {{ printf(\"ok   %s\\n\", {s}); z_passed++; }} }}\n", .{ cc2, info.c_name, nm, nm });
                            } else {
                                try w.print("  {{ {s} z_r = {s}(); if (z_r.err != 0u) {{ printf(\"FAIL %s (error %s)\\n\", {s}, zrt_error_name(z_r.err)); z_failed++; }} else {{ printf(\"ok   %s\\n\", {s}); z_passed++; }} }}\n", .{ cc2, info.c_name, nm, nm });
                            }
                        },
                        else => {
                            const rcc = try self.cType(info.ret);
                            try w.print("  {{ {s} z_r = {s}(); (void)z_r; printf(\"ok   %s\\n\", {s}); z_passed++; }}\n", .{ rcc, info.c_name, nm });
                        },
                    }
                    _ = try self.emitFixtureCall(w, &m, "after_each");
                }
            }
            _ = try self.emitFixtureCall(w, &self.opts.modules[0], "after_all");
            if (self.opts.test_bench) {
                try w.writeAll("  zrt_flush();\n  printf(\"bench: %d benches, %d failed\\n\", z_benches, z_failed);\n  return z_failed == 0 ? 0 : 1;\n}\n");
            } else {
                try w.writeAll("  zrt_flush();\n  printf(\"test: %d passed, %d failed, %d skipped\\n\", z_passed, z_failed, z_skipped);\n  return z_failed == 0 ? 0 : 1;\n}\n");
            }
            return;
        }
        const main_fn = self.findMainFn() orelse {
            return self.cgErr("E0901", .{}, "codegen: no entry point `fn main` in the compilation unit", .{});
        };
        // RFC-0014: capture process args for std.process (`zrt_set_args`).
        try w.writeAll("void zrt_set_args(int argc, char **argv);\n");
        try w.writeAll("int main(int argc, char **argv) {\n  zrt_set_args(argc, argv);\n");
        if (self.opts.coverage and self.cov_emitted) try w.writeAll("  atexit(z_cov_dump);\n");
        if (reg) try w.writeAll("  zrt_register_errors(z_error_table, sizeof(z_error_table) / sizeof(z_error_table[0]));\n");
        switch (main_fn.ret) {
            .void => try w.print("  {s}();\n", .{main_fn.c_name}),
            .error_union => |inner| {
                if (isVoid(inner.*)) {
                    const rc = try self.cType(main_fn.ret);
                    try w.print("  {{ {s} z_rc = {s}(); if (z_rc.err != 0u) {{ zrt_uncaught_error(z_rc.err); return 1; }} }}\n", .{ rc, main_fn.c_name });
                } else {
                    const rc = try self.cType(main_fn.ret);
                    try w.print("  {{ {s} z_rc = {s}(); if (z_rc.err != 0u) {{ zrt_uncaught_error(z_rc.err); return 1; }} }}\n", .{ rc, main_fn.c_name });
                }
            },
            .int => {
                // M3-48: `fn main() -> i32` 的返回值作为进程退出码（§16 CLI 约定）。
                try w.print("  int z_main_rc = (int){s}();\n", .{main_fn.c_name});
                try w.writeAll("  zrt_flush();\n  return z_main_rc;\n}\n");
                return;
            },
            .bool_ => {
                try w.print("  bool z_main_rc = {s}();\n", .{main_fn.c_name});
                try w.writeAll("  zrt_flush();\n  return z_main_rc ? 0 : 1;\n}\n");
                return;
            },
            else => try w.print("  (void){s}();\n", .{main_fn.c_name}),
        }
        try w.writeAll("  zrt_flush();\n  return 0;\n}\n");
    }

    // ==== end of struct methods ====
};

fn isPrimitiveName(name: []const u8) bool {
    const names = [_][]const u8{
        "void", "bool", "char", "str", "i8",    "i16",   "i32", "i64",
        "u8",   "u16",  "u32",  "u64", "isize", "usize", "f32", "f64",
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

/// Common integer type of two arithmetic operands: identical types stay put,
/// otherwise the wider type wins (at equal width the signed one wins, so a
/// `u32`/`i32` mix keeps overflow checks that can actually fire). Returns null
/// unless BOTH sides are integer types — floats, pointers, aggregates and
/// enums must keep the caller's own fallback.
fn unifyIntTy(a: Ty, b: Ty) ?Ty {
    if (!isIntLike(a) or !isIntLike(b)) return null;
    const ai: ?Ty.IntTy = switch (a) {
        .int => |i| i,
        else => null,
    };
    const bi: ?Ty.IntTy = switch (b) {
        .int => |i| i,
        else => null,
    };
    if (ai == null) return b; // char_ widens to whatever the other side is
    if (bi == null) return a;
    if (ai.?.bits == bi.?.bits and ai.?.signed == bi.?.signed) return a;
    if (ai.?.bits != bi.?.bits) return if (ai.?.bits > bi.?.bits) a else b;
    return if (ai.?.signed) a else b;
}

fn isUnknown(t: Ty) bool {
    return switch (t) {
        .unknown => true,
        else => false,
    };
}

/// `"dyn Shape"` -> `"Shape"`; null when the name is not a dyn type.
fn dynIfaceOfName(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "dyn ")) return null;
    const rest = std.mem.trim(u8, name["dyn ".len..], " ");
    if (rest.len == 0) return null;
    return rest;
}

fn typeRefHasSelf(r: *const ast.TypeRef) bool {
    return switch (r.*) {
        .named => |n| std.mem.eql(u8, n.name, "Self") or blk: {
            for (n.args) |a| if (typeRefHasSelf(a)) break :blk true;
            break :blk false;
        },
        .slice => |e| typeRefHasSelf(e),
        .many_ptr => |e| typeRefHasSelf(e),
        .array => |a| typeRefHasSelf(a.elem),
        .inferred_array => |e| typeRefHasSelf(e),
        .optional => |e| typeRefHasSelf(e),
        .error_union => |e| typeRefHasSelf(e),
        .error_set_union => |x| typeRefHasSelf(x.payload),
        .int_lit => false,
        .array_param => |x| typeRefHasSelf(x.elem),
        .ptr => |x| typeRefHasSelf(x.child),
        .raw_ptr => |x| typeRefHasSelf(x.child),
        .func => |f| blk: {
            for (f.params) |x| if (typeRefHasSelf(x)) break :blk true;
            if (f.ret) |x| break :blk typeRefHasSelf(x);
            break :blk false;
        },
    };
}

fn byteMin(bytes: []const u8) i128 {
    if (bytes.len == 0) return 0;
    var m: u8 = 255;
    for (bytes) |b| m = @min(m, b);
    return m;
}

fn byteMax(bytes: []const u8) i128 {
    var m: u8 = 0;
    for (bytes) |b| m = @max(m, b);
    return m;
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
        "auto",     "break",    "case",     "char",   "const",   "continue",
        "default",  "do",       "double",   "else",   "enum",    "extern",
        "float",    "for",      "goto",     "if",     "inline",  "int",
        "long",     "register", "restrict", "return", "short",   "signed",
        "sizeof",   "static",   "struct",   "switch", "typedef", "union",
        "unsigned", "void",     "volatile", "while",  "bool",    "true",
        "false",    "NULL",     "main",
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

    fn index(self: *TestBuilder, obj: *ast.Expr, idx: *ast.Expr) *ast.Expr {
        return self.e(.{ .index = .{ .obj = obj, .index = idx, .span = .{} } });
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

    fn structInitExplicit(self: *TestBuilder, type_name: []const u8, type_args: []const *ast.TypeRef, fields: []const ast.FieldInit) *ast.Expr {
        return self.e(.{ .struct_init = .{ .type_name = type_name, .type_args = type_args, .fields = fields, .span = .{} } });
    }

    fn callExplicit(self: *TestBuilder, callee: *ast.Expr, type_args: []const *ast.TypeRef, args: []const *ast.Expr) *ast.Expr {
        return self.e(.{ .call = .{ .callee = callee, .args = args, .type_args = type_args, .span = .{} } });
    }

    fn builtinTypeArg(self: *TestBuilder, name: []const u8, tr: *ast.TypeRef, args: []const *ast.Expr) *ast.Expr {
        return self.e(.{ .builtin = .{ .name = name, .args = args, .type_arg = tr, .span = .{} } });
    }

    fn scopeExpr(self: *TestBuilder, body: *ast.Block) *ast.Expr {
        return self.e(.{ .scope_block = .{ .body = body, .span = .{} } });
    }

    fn spawnStmt(self: *TestBuilder, callee: *ast.Expr, detach: bool) *ast.Stmt {
        return self.s(.{ .spawn_stmt = .{ .callee = callee, .detach = detach, .span = .{} } });
    }

    fn funcTyRef(self: *TestBuilder, params: []const *ast.TypeRef, ret: ?*ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .func = .{ .params = params, .ret = ret } };
        return p;
    }

    fn arrayLitExpr(self: *TestBuilder, elem_ty: *ast.TypeRef, elems: []const *ast.Expr) *ast.Expr {
        return self.e(.{ .array_lit = .{ .ty = self.arrayTy(@intCast(elems.len), elem_ty), .elems = elems, .span = .{} } });
    }

    fn sliceTy(self: *TestBuilder, elem: *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .slice = elem };
        return p;
    }

    fn rawPtrTy(self: *TestBuilder, child: *ast.TypeRef, mutable: bool) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .raw_ptr = .{ .child = child, .mutable = mutable } };
        return p;
    }

    fn arrayTy(self: *TestBuilder, len: u64, elem: *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .array = .{ .len = len, .elem = elem } };
        return p;
    }

    fn s(self: *TestBuilder, v: ast.Stmt) *ast.Stmt {
        const p = self.alloc.create(ast.Stmt) catch unreachable;
        p.* = v;
        return p;
    }

    fn arenaStmts(self: *TestBuilder, list: []const *ast.Stmt) []const *ast.Stmt {
        return self.alloc.dupe(*ast.Stmt, list) catch unreachable;
    }

    fn exprs(self: *TestBuilder, list: []const *ast.Expr) []const *ast.Expr {
        return self.alloc.dupe(*ast.Expr, list) catch unreachable;
    }

    fn arenaItems(self: *TestBuilder, list: []const ast.Item) []const ast.Item {
        return self.alloc.dupe(ast.Item, list) catch unreachable;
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

    /// RFC-0015: unresolved `[N]T` generic declaration ref (defensive tests).
    fn arrayParamRef(self: *TestBuilder, name: []const u8, elem: *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .array_param = .{ .name = name, .elem = elem } };
        return p;
    }

    /// RFC-0015: integer value argument in a type-ref list (`Buf<i32, 4>`).
    fn intLitRef(self: *TestBuilder, v: u64) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .int_lit = v };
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

    fn optionalTy(self: *TestBuilder, child: *ast.TypeRef) *ast.TypeRef {
        const p = self.alloc.create(ast.TypeRef) catch unreachable;
        p.* = .{ .optional = child };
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

    fn ifaceDecl(self: *TestBuilder, name: []const u8, methods: []const *ast.FnDecl) *ast.InterfaceDecl {
        const p = self.alloc.create(ast.InterfaceDecl) catch unreachable;
        p.* = .{ .name = name, .methods = methods, .span = .{} };
        return p;
    }

    fn implDecl(self: *TestBuilder, iface: []const u8, target: []const u8, methods: []const *ast.FnDecl) *ast.ImplDecl {
        const p = self.alloc.create(ast.ImplDecl) catch unreachable;
        p.* = .{ .interface = iface, .target = target, .methods = methods, .span = .{} };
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

    fn errorPayloadFile(self: *TestBuilder) *ast.File {
        const i32t = self.namedTy("i32");
        const err_ty = self.alloc.create(ast.TypeRef) catch unreachable;
        err_ty.* = .{ .error_set_union = .{ .set = "FileError", .payload = i32t } };
        const vs = self.alloc.alloc(ast.ErrorVariant, 2) catch unreachable;
        vs[0] = .{ .name = "not_found", .payload = i32t, .span = .{} };
        vs[1] = .{ .name = "plain", .payload = null, .span = .{} };
        const esd = self.alloc.create(ast.ErrorSetDecl) catch unreachable;
        esd.* = .{ .name = "FileError", .variants = vs, .span = .{} };
        const open = self.fnDeclPtr("open", &[_]ast.Param{}, err_ty, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.retStmt(self.call(self.ident("error.not_found"), self.exprs(&[_]*ast.Expr{self.intLit("7")}))),
        }), null), &[_][]const u8{});
        const plain = self.fnDeclPtr("plain_err", &[_]ast.Param{}, err_ty, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.retStmt(self.ident("error.plain")),
        }), null), &[_][]const u8{});
        const tv = self.e(.{ .try_expr = .{ .operand = self.call(self.ident("open"), self.exprs(&[_]*ast.Expr{})), .span = .{} } });
        const relay = self.fnDeclPtr("relay", &[_]ast.Param{}, err_ty, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.letStmt("x", i32t, tv, false),
            self.retStmt(self.ident("x")),
        }), null), &[_][]const u8{});
        // match err { .not_found(code) => { code }, .plain => { -1 } }
        const arms = self.alloc.alloc(ast.MatchExpr.Arm, 2) catch unreachable;
        arms[0] = .{ .pattern = .{ .variant = .{ .name = "not_found", .binding = "code", .span = .{} } }, .body = self.block(self.arenaStmts(&[_]*ast.Stmt{}), self.ident("code")) };
        arms[1] = .{ .pattern = .{ .variant = .{ .name = "plain", .binding = null, .span = .{} } }, .body = self.block(self.arenaStmts(&[_]*ast.Stmt{}), self.intLit("0")) };
        const me = self.alloc.create(ast.MatchExpr) catch unreachable;
        me.* = .{ .subject = self.ident("err"), .arms = arms, .span = .{} };
        const match_e = self.e(.{ .match_expr = me });
        const close_ret = self.block(self.arenaStmts(&[_]*ast.Stmt{self.retStmt(match_e)}), null);
        const handler = self.e(.{ .block = close_ret });
        const catch_e = self.e(.{ .catch_expr = .{ .operand = self.call(self.ident("open"), self.exprs(&[_]*ast.Expr{})), .binding = "err", .handler = handler, .span = .{} } });
        const handle = self.fnDeclPtr("handle", &[_]ast.Param{}, i32t, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.letStmt("v", i32t, catch_e, false),
            self.retStmt(self.ident("v")),
        }), null), &[_][]const u8{});
        const i64t = self.namedTy("i64");
        const main = self.fnDeclPtr("main", &[_]ast.Param{}, null, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.letStmt("v", i32t, self.call(self.ident("handle"), self.exprs(&[_]*ast.Expr{})), false),
            self.exprStmt(self.builtin("@print_i", self.exprs(&[_]*ast.Expr{self.cast(self.ident("v"), i64t)}))),
            self.exprStmt(self.builtin("@println", self.exprs(&[_]*ast.Expr{self.strLit("")}))),
        }), null), &[_][]const u8{});
        return self.file(self.arenaItems(&[_]ast.Item{
            .{ .error_set_decl = esd },
            .{ .fn_decl = open },
            .{ .fn_decl = plain },
            .{ .fn_decl = relay },
            .{ .fn_decl = handle },
            .{ .fn_decl = main },
        }));
    }

    fn errorVoidStrFile(self: *TestBuilder) *ast.File {
        const i32t = self.namedTy("i32");
        const strt = self.namedTy("str");
        const voidt = self.namedTy("void");
        const everr = self.errUnionTy(voidt);
        const vs = self.alloc.alloc(ast.ErrorVariant, 3) catch unreachable;
        vs[0] = .{ .name = "not_found", .payload = i32t, .span = .{} };
        vs[1] = .{ .name = "text", .payload = strt, .span = .{} };
        vs[2] = .{ .name = "plain", .payload = null, .span = .{} };
        const esd = self.alloc.create(ast.ErrorSetDecl) catch unreachable;
        esd.* = .{ .name = "FileError", .variants = vs, .span = .{} };
        const open_v = self.fnDeclPtr("open_v", &[_]ast.Param{}, everr, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.retStmt(self.call(self.ident("error.not_found"), self.exprs(&[_]*ast.Expr{self.intLit("7")}))),
        }), null), &[_][]const u8{});
        const open_s = self.fnDeclPtr("open_s", &[_]ast.Param{}, everr, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.retStmt(self.call(self.ident("error.text"), self.exprs(&[_]*ast.Expr{self.strLit("hello-payload")}))),
        }), null), &[_][]const u8{});
        const tv = self.e(.{ .try_expr = .{ .operand = self.call(self.ident("open_v"), self.exprs(&[_]*ast.Expr{})), .span = .{} } });
        const relay_v = self.fnDeclPtr("relay_v", &[_]ast.Param{}, everr, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.exprStmt(tv),
        }), null), &[_][]const u8{});
        // main: catch open_v and open_s; match all 3 variants (payload bindings exercised).
        const arms = self.alloc.alloc(ast.MatchExpr.Arm, 3) catch unreachable;
        arms[0] = .{ .pattern = .{ .variant = .{ .name = "not_found", .binding = "code", .span = .{} } }, .body = self.block(self.arenaStmts(&[_]*ast.Stmt{}), null) };
        arms[1] = .{ .pattern = .{ .variant = .{ .name = "text", .binding = "msg", .span = .{} } }, .body = self.block(self.arenaStmts(&[_]*ast.Stmt{}), null) };
        arms[2] = .{ .pattern = .{ .variant = .{ .name = "plain", .binding = null, .span = .{} } }, .body = self.block(self.arenaStmts(&[_]*ast.Stmt{}), null) };
        const me = self.alloc.create(ast.MatchExpr) catch unreachable;
        me.* = .{ .subject = self.ident("err"), .arms = arms, .span = .{} };
        const catch_v = self.e(.{ .catch_expr = .{ .operand = self.call(self.ident("open_v"), self.exprs(&[_]*ast.Expr{})), .binding = "err", .handler = self.e(.{ .block = self.block(self.arenaStmts(&[_]*ast.Stmt{self.exprStmt(self.e(.{ .match_expr = me }))}), null) }), .span = .{} } });
        const catch_s = self.e(.{ .catch_expr = .{ .operand = self.call(self.ident("open_s"), self.exprs(&[_]*ast.Expr{})), .binding = "err", .handler = self.e(.{ .block = self.block(self.arenaStmts(&[_]*ast.Stmt{self.exprStmt(self.e(.{ .match_expr = me }))}), null) }), .span = .{} } });
        const main = self.fnDeclPtr("main", &[_]ast.Param{}, null, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.exprStmt(catch_v),
            self.exprStmt(catch_s),
        }), null), &[_][]const u8{});
        return self.file(self.arenaItems(&[_]ast.Item{
            .{ .error_set_decl = esd },
            .{ .fn_decl = open_v },
            .{ .fn_decl = open_s },
            .{ .fn_decl = relay_v },
            .{ .fn_decl = main },
        }));
    }

    fn errorAggregateFile(self: *TestBuilder) *ast.File {
        const i32t = self.namedTy("i32");
        const i64t = self.namedTy("i64");
        const voidt = self.namedTy("void");
        const everr = self.errUnionTy(voidt);
        const pair_t = self.namedTy("Pair");
        const arr_t = self.arrayTy(4, i32t);
        const pair_struct = self.structDecl("Pair", self.alloc.dupe(ast.FieldDecl, &[_]ast.FieldDecl{
            .{ .name = "x", .ty = i32t, .span = .{} },
            .{ .name = "y", .ty = i32t, .span = .{} },
        }) catch unreachable, &[_]*ast.FnDecl{});
        const vs = self.alloc.alloc(ast.ErrorVariant, 2) catch unreachable;
        vs[0] = .{ .name = "pair", .payload = pair_t, .span = .{} };
        vs[1] = .{ .name = "arr", .payload = arr_t, .span = .{} };
        const esd = self.alloc.create(ast.ErrorSetDecl) catch unreachable;
        esd.* = .{ .name = "FileError", .variants = vs, .span = .{} };
        const pair_val = self.structInit("Pair", self.alloc.dupe(ast.FieldInit, &[_]ast.FieldInit{
            .{ .name = "x", .value = self.intLit("1"), .span = .{} },
            .{ .name = "y", .value = self.intLit("2"), .span = .{} },
        }) catch unreachable);
        const fail_pair = self.fnDeclPtr("fail_pair", &[_]ast.Param{}, everr, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.retStmt(self.call(self.ident("error.pair"), self.exprs(&[_]*ast.Expr{pair_val}))),
        }), null), &[_][]const u8{});
        const arr_val = self.arrayLitExpr(i32t, self.exprs(&[_]*ast.Expr{ self.intLit("1"), self.intLit("2"), self.intLit("3"), self.intLit("4") }));
        const fail_arr = self.fnDeclPtr("fail_arr", &[_]ast.Param{}, everr, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.retStmt(self.call(self.ident("error.arr"), self.exprs(&[_]*ast.Expr{arr_val}))),
        }), null), &[_][]const u8{});
        const pbind = self.ident("p");
        const abind = self.ident("a");
        const pair_arm = self.alloc.create(ast.MatchExpr.Arm) catch unreachable;
        pair_arm.* = .{
            .pattern = .{ .variant = .{ .name = "pair", .binding = "p", .span = .{} } },
            .body = self.block(self.arenaStmts(&[_]*ast.Stmt{
                self.exprStmt(self.builtin("@print_i", self.exprs(&[_]*ast.Expr{self.cast(self.binary(.add, self.field(pbind, "x"), self.field(pbind, "y")), i64t)}))),
            }), null),
        };
        const arr_arm = self.alloc.create(ast.MatchExpr.Arm) catch unreachable;
        arr_arm.* = .{
            .pattern = .{ .variant = .{ .name = "arr", .binding = "a", .span = .{} } },
            .body = self.block(self.arenaStmts(&[_]*ast.Stmt{
                self.exprStmt(self.builtin("@print_i", self.exprs(&[_]*ast.Expr{self.cast(self.index(abind, self.intLit("2")), i64t)}))),
            }), null),
        };
        const arms = self.alloc.alloc(ast.MatchExpr.Arm, 2) catch unreachable;
        arms[0] = pair_arm.*;
        arms[1] = arr_arm.*;
        const me1 = self.alloc.create(ast.MatchExpr) catch unreachable;
        me1.* = .{ .subject = self.ident("err"), .arms = arms, .span = .{} };
        const me2 = self.alloc.create(ast.MatchExpr) catch unreachable;
        me2.* = .{ .subject = self.ident("err"), .arms = arms, .span = .{} };
        const catch_pair = self.e(.{ .catch_expr = .{ .operand = self.call(self.ident("fail_pair"), self.exprs(&[_]*ast.Expr{})), .binding = "err", .handler = self.e(.{ .block = self.block(self.arenaStmts(&[_]*ast.Stmt{self.exprStmt(self.e(.{ .match_expr = me1 }))}), null) }), .span = .{} } });
        const catch_arr = self.e(.{ .catch_expr = .{ .operand = self.call(self.ident("fail_arr"), self.exprs(&[_]*ast.Expr{})), .binding = "err", .handler = self.e(.{ .block = self.block(self.arenaStmts(&[_]*ast.Stmt{self.exprStmt(self.e(.{ .match_expr = me2 }))}), null) }), .span = .{} } });
        const main = self.fnDeclPtr("main", &[_]ast.Param{}, null, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.exprStmt(catch_pair),
            self.exprStmt(catch_arr),
        }), null), &[_][]const u8{});
        return self.file(self.arenaItems(&[_]ast.Item{
            .{ .struct_decl = pair_struct },
            .{ .error_set_decl = esd },
            .{ .fn_decl = fail_pair },
            .{ .fn_decl = fail_arr },
            .{ .fn_decl = main },
        }));
    }
    fn comptimeArrayProgram(self: *TestBuilder, items: []const i128, map_values: bool, type_len: u64) !struct { file: *ast.File, prog: *types.Program } {
        const i32t = self.namedTy("i32");
        const i64t = self.namedTy("i64");
        const arr_ty = self.arrayTy(type_len, i32t);
        const ctx = self.alloc.create(types.TypeCtx) catch unreachable;
        ctx.* = try types.TypeCtx.init(self.alloc);
        const prog = self.alloc.create(types.Program) catch unreachable;
        prog.* = types.Program.init(self.alloc, ctx);
        const i32id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
        const arr_id = try ctx.add(.{ .array = .{ .len = type_len, .elem = i32id } });
        const c1 = self.comptimeBlockExpr();
        const c2 = self.comptimeBlockExpr();
        if (map_values) {
            try prog.expr_types.put(c1, arr_id);
            try prog.expr_types.put(c2, arr_id);
            try prog.comptime_values.put(c1, .{ .array_items = items });
            try prog.comptime_values.put(c2, .{ .array_items = items });
        }
        const cd = self.alloc.create(ast.ConstDecl) catch unreachable;
        cd.* = .{ .name = "TBL", .ty = arr_ty, .value = c1, .span = .{} };
        const xs = self.ident("xs");
        const main = self.fnDeclPtr("main", &[_]ast.Param{}, null, self.block(self.arenaStmts(&[_]*ast.Stmt{
            self.letStmt("xs", arr_ty, c2, false),
            self.exprStmt(self.builtin("@print_i", self.exprs(&[_]*ast.Expr{self.cast(self.index(xs, self.intLit("0")), i64t)}))),
            self.exprStmt(self.builtin("@println", self.exprs(&[_]*ast.Expr{self.strLit("")}))),
        }), null), &[_][]const u8{});
        return .{ .file = self.file(self.arenaItems(&[_]ast.Item{
            .{ .const_decl = cd },
            .{ .fn_decl = main },
        })), .prog = prog };
    }
    fn comptimeBlockExpr(self: *TestBuilder) *ast.Expr {
        const b = self.block(self.arenaStmts(&[_]*ast.Stmt{}), null);
        return self.e(.{ .comptime_block = .{ .block = b, .span = .{} } });
    }

    fn emitProgram(self: *TestBuilder, f: *const ast.File) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        try emit(self.alloc, .{
            .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
        }, out.writer());
        return out.items;
    }

    fn emitProgramCoverage(self: *TestBuilder, f: *const ast.File) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        try emit(self.alloc, .{
            .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
            .coverage = true,
        }, out.writer());
        return out.items;
    }

    /// Emit and collect §8.4.5 elimination counters.
    fn emitProgramStats(self: *TestBuilder, f: *const ast.File, stats: *CheckStats) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        try emit(self.alloc, .{
            .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
            .stats = stats,
        }, out.writer());
        return out.items;
    }

    /// Emit with a checked `types.Program` (type oracle + instantiations).
    fn emitTestProgram(self: *TestBuilder, f: *const ast.File, filter: ?[]const u8, bench: bool, iters: u32) ![]const u8 {
        var out = std.ArrayList(u8).init(self.alloc);
        try emit(self.alloc, .{
            .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
            .test_mode = true,
            .test_filter = filter,
            .test_bench = bench,
            .test_iters = iters,
        }, out.writer());
        return out.items;
    }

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
        try self.compileRunFiles(c_source, expected_stdout, &.{});
    }

    /// Compile+run the generated C together with extra C translation units
    /// (used for extern-callback ABI tests, RFC-0011).
    fn compileRunFiles(self: *TestBuilder, c_source: []const u8, expected_stdout: []const u8, extra_sources: []const []const u8) !void {
        try self.compileRunFilesExpect(c_source, expected_stdout, extra_sources, 0, &.{});
    }

    fn compileRunExpect(self: *TestBuilder, c_source: []const u8, expected_stdout: []const u8, expected_exit: u8) !void {
        try self.compileRunFilesExpect(c_source, expected_stdout, &.{}, expected_exit, &.{});
    }

    /// Compile+run the generated C and execute it with extra process argv
    /// (RFC-0014 argv capture tests).
    fn compileRunWithArgs(self: *TestBuilder, c_source: []const u8, expected_stdout: []const u8, run_args: []const []const u8) !void {
        try self.compileRunFilesExpect(c_source, expected_stdout, &.{}, 0, run_args);
    }

    /// 清掉**上一轮被 kill -9 杀掉**时留下的 `/tmp/zcg_test_*`（只删 1 小时以前的，
    /// 避免误删并发测试正在用的目录）。每个测试进程只扫一次。
    fn sweepStaleZcgDirs(alloc: std.mem.Allocator) void {
        _ = alloc;
        const S = struct {
            var done: bool = false;
        };
        if (S.done) return;
        S.done = true;
        var dir = std.fs.openDirAbsolute("/tmp", .{ .iterate = true }) catch return;
        defer dir.close();
        var it = dir.iterate();
        const now_ns: i128 = std.time.nanoTimestamp();
        const cutoff_ns: i128 = 3600 * std.time.ns_per_s;
        while (it.next() catch null) |ent| {
            if (ent.kind != .directory) continue;
            if (!std.mem.startsWith(u8, ent.name, "zcg_test_")) continue;
            const stamp_s = ent.name["zcg_test_".len..];
            const stamp = std.fmt.parseInt(i128, stamp_s, 10) catch continue;
            if (now_ns - stamp < cutoff_ns) continue; // 可能是正在跑的，留着
            var path_buf: [256]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/tmp/{s}", .{ent.name}) catch continue;
            std.fs.deleteTreeAbsolute(path) catch {};
        }
    }

    fn compileRunFilesExpect(self: *TestBuilder, c_source: []const u8, expected_stdout: []const u8, extra_sources: []const []const u8, expected_exit: u8, run_args: []const []const u8) !void {
        std.fs.cwd().access("runtime/zrt.c", .{}) catch return error.SkipZigTest;
        const zig = self.findZig() orelse return error.SkipZigTest;
        // 临时目录**必须真的被删掉**：这里是 `zig build test` 里编译并运行生成 C 的地方，
        // 每次调用建一个 `/tmp/zcg_test_<纳秒戳>`。以前完全没有清理逻辑 —— 反复跑测试会在
        // /tmp 里累积成千上万个目录（实测 2736 个、约 1 GB）。两件事一起做：
        //   ① `defer` 删除本目录：正常返回、出错、`return error...` 都会走到（kill -9 除外）；
        //   ② 进程内**首次**进入时扫掉上一轮 kill -9 留下的陈旧目录（超过 1 小时的）。
        sweepStaleZcgDirs(self.alloc);
        const stamp = std.time.nanoTimestamp();
        const dir = try std.fmt.allocPrint(self.alloc, "/tmp/zcg_test_{d}", .{stamp});
        try std.fs.makeDirAbsolute(dir);
        defer std.fs.deleteTreeAbsolute(dir) catch {}; // ① 本目录：任何非 SIGKILL 退出都会删
        const c_path = try std.fmt.allocPrint(self.alloc, "{s}/program.c", .{dir});
        {
            var f = try std.fs.createFileAbsolute(c_path, .{});
            defer f.close();
            try f.writeAll(c_source);
        }
        var args = std.ArrayList([]const u8).init(self.alloc);
        try args.appendSlice(&[_][]const u8{
            zig, "cc", "-std=c11", "-O1", "-pthread", "-Wall", "-Wextra", "-Werror", "-I", "runtime", c_path,
        });
        for (extra_sources, 0..) |src, i| {
            const ep = try std.fmt.allocPrint(self.alloc, "{s}/extra_{d}.c", .{ dir, i });
            var f = try std.fs.createFileAbsolute(ep, .{});
            try f.writeAll(src);
            f.close();
            try args.append(ep);
        }
        try args.append("runtime/zrt.c");
        const exe_path = try std.fmt.allocPrint(self.alloc, "{s}/program", .{dir});
        try args.appendSlice(&[_][]const u8{ "-o", exe_path });
        const comp = try std.process.Child.run(.{
            .allocator = self.alloc,
            .argv = args.items,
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
        var run_argv = std.ArrayList([]const u8).init(self.alloc);
        try run_argv.append(exe_path);
        try run_argv.appendSlice(run_args);
        const run = try std.process.Child.run(.{
            .allocator = self.alloc,
            .argv = run_argv.items,
            .max_output_bytes = 16 * 1024 * 1024,
        });
        switch (run.term) {
            .Exited => |code| {
                if (code != expected_exit) {
                    std.debug.print("\n=== program failed (exit {d}, expected {d}) ===\nstdout:\n{s}\nstderr:\n{s}\n=== C ===\n{s}\n", .{ code, expected_exit, run.stdout, run.stderr, c_source });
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
    // Checked helpers remain where a runtime value could overflow.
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
    try testing.expect(std.mem.indexOf(u8, c, "ze_void z_ping(void);") != null);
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
    pair_decl.generics = &[_]ast.GenericParam{ .{ .name = "A" }, .{ .name = "B" } };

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
        .base_name = "Box",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{"i32"},
        .mangled = "Box$i32",
        .struct_decl = box_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Box",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{str_id},
        .type_names = &[_][]const u8{"str"},
        .mangled = "Box$str",
        .struct_decl = box_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Pair",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{ i32_id, str_id },
        .type_names = &[_][]const u8{ "i32", "str" },
        .mangled = "Pair$i32$str",
        .struct_decl = pair_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Box",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{box_i32_id},
        .type_names = &[_][]const u8{"Box$i32"},
        .mangled = "Box$Box$i32",
        .struct_decl = box_decl,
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
        .base_name = "Maybe",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{"i32"},
        .mangled = "Maybe$i32",
        .struct_decl = null,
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

test "codegen: §8.4.3 check elimination + stats (const index / dedupe / fold / for-in)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    // fn main() -> void {
    //     var a = [3]i32{10, 20, 30};
    //     var i: usize = 1;
    //     let c = a[2];            // const index -> eliminated
    //     let d = a[i];            // check emitted
    //     let e = a[i] + a[i];     // 1 check emitted, 1 duplicate eliminated
    //     @print_i((c + d + e) as i64); @println("");
    //     @print_i((2 + 3) as i64); @println("");   // constant-folded
    //     for item in a { @print_i(item as i64); } @println("");  // iter BCE
    // }
    const usize_t = t.namedTy("usize");
    const i32t = t.namedTy("i32");
    const a_expr = t.e(.{ .array_lit = .{
        .ty = t.namedTy("i32"),
        .elems = &[_]*ast.Expr{ t.intLit("10"), t.intLit("20"), t.intLit("30") },
        .span = .{},
    } });
    // Fix the array literal's declared type to [3]i32.
    const arr_ty = t.alloc.create(ast.TypeRef) catch unreachable;
    arr_ty.* = .{ .array = .{ .len = 3, .elem = i32t } };
    a_expr.array_lit.ty = arr_ty;

    const c_ident = t.ident("c");
    const d_ident = t.ident("d");
    const e_ident = t.ident("e");
    const i_ident = t.ident("i");
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("a", arr_ty, a_expr, true),
        t.letStmt("i", usize_t, t.intLit("1"), true),
        t.letStmt("c", null, t.e(.{ .index = .{ .obj = t.ident("a"), .index = t.intLit("2"), .span = .{} } }), false),
        t.letStmt("d", null, t.e(.{ .index = .{ .obj = t.ident("a"), .index = i_ident, .span = .{} } }), false),
        t.letStmt("e", null, t.binary(
            .add,
            t.e(.{ .index = .{ .obj = t.ident("a"), .index = i_ident, .span = .{} } }),
            t.e(.{ .index = .{ .obj = t.ident("a"), .index = i_ident, .span = .{} } }),
        ), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(
            t.binary(.add, t.binary(.add, c_ident, d_ident), e_ident),
            t.namedTy("i64"),
        )})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.binary(.add, t.intLit("2"), t.intLit("3")), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.s(.{ .for_stmt = .{
            .binding = "item",
            .iter = t.ident("a"),
            .body = t.block(&[_]*ast.Stmt{
                t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("item"), t.namedTy("i64"))})),
            }, null),
            .span = .{},
        } }),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{.{ .fn_decl = main }});

    var stats = CheckStats{};
    const c = try t.emitProgramStats(f, &stats);
    try t.compileRun(c, "90\n5\n102030\n");

    // (b) constant index: no runtime check for a[2]; out-of-range is a compile error.
    try testing.expect(std.mem.indexOf(u8, c, "check_index((size_t)(2), 3)") == null);
    // (d) duplicate a[i] checks deduped inside one statement.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, c, "zrt_check_index("));
    // (f) 2 + 3 folded, no checked helper emitted for it.
    try testing.expect(std.mem.indexOf(u8, c, "zrt_print_i((int64_t)(5))") != null);
    // (a) for-in over [3]i32 has no per-element bounds check.
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, c, "zrt_check_index((size_t)(item)"));

    try testing.expectEqual(@as(u64, 4), stats.emitted);
    try testing.expectEqual(@as(u64, 5), stats.eliminated);
    try testing.expectEqual(@as(u64, 1), stats.iter);
    try testing.expectEqual(@as(u64, 3), stats.const_);
    try testing.expectEqual(@as(u64, 0), stats.merge);
    try testing.expectEqual(@as(u64, 1), stats.dup);

    // Out-of-bounds constant index must be diagnosed at compile time.
    const bad_body = t.block(&[_]*ast.Stmt{
        t.letStmt("a", arr_ty, a_expr, true),
        t.letStmt("x", null, t.e(.{ .index = .{ .obj = t.ident("a"), .index = t.intLit("5"), .span = .{} } }), false),
    }, null);
    const bad_main = t.fnDeclPtr("main2", &[_]ast.Param{}, null, bad_body, &[_][]const u8{});
    const bad_file = t.file(&[_]ast.Item{.{ .fn_decl = bad_main }});
    var bad_stats = CheckStats{};
    try testing.expectError(error.CodegenFailed, t.emitProgramStats(bad_file, &bad_stats));
}

test "codegen: §8.4.3.3 slice range merged + const folding arithmetic" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    // fn main() -> void {
    //     let s = "hello"[1..3];       // constant, length-known -> merged check
    //     @println(s);
    //     @print_i((2 + 3 * 4) as i64); @println("");  // folded to 14
    // }
    const s_expr = t.e(.{ .slice_expr = .{
        .obj = t.strLit("hello"),
        .start = t.intLit("1"),
        .end = t.intLit("3"),
        .span = .{},
    } });
    const mul = t.binary(.mul, t.intLit("3"), t.intLit("4"));
    const add = t.binary(.add, t.intLit("2"), mul);
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("s", null, s_expr, false),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.ident("s")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(add, t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{.{ .fn_decl = main }});

    var stats = CheckStats{};
    const c = try t.emitProgramStats(f, &stats);
    try t.compileRun(c, "el\n14\n");
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, c, "zrt_str_sub("));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, c, "zrt_add_i32("));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, c, "zrt_mul_i32("));
    try testing.expectEqual(@as(u64, 1), stats.merge);
    // 3*4 and 2+12 are folded; the string range merge is counted as merge, not const.
    try testing.expectEqual(@as(u64, 2), stats.const_);
    try testing.expectEqual(@as(u64, 0), stats.emitted);
}

test "codegen: §8.4.3.4 while-induction bounds elimination + emitted/C consistency" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    // fn main() -> void {
    //     var a = [4]i32{1,2,3,4};
    //     var sum: i32 = 0;
    //     var i: usize = 0;
    //     while (i < @len(a)) { sum += a[i]; i += 1; }
    //     @print_i(sum as i64); @println("");
    // }
    const usz = t.namedTy("usize");
    const i32t = t.namedTy("i32");
    const arr_ty = t.alloc.create(ast.TypeRef) catch unreachable;
    arr_ty.* = .{ .array = .{ .len = 4, .elem = i32t } };
    const i_ident = t.ident("i");
    const a_ident = t.ident("a");
    const sum_ident = t.ident("sum");
    const body = t.block(&[_]*ast.Stmt{
        t.assignStmt(sum_ident, .add, t.e(.{ .index = .{ .obj = a_ident, .index = i_ident, .span = .{} } })),
        t.assignStmt(i_ident, .add, t.intLit("1")),
    }, null);
    const cond = t.binary(.lt, i_ident, t.builtin("@len", &[_]*ast.Expr{a_ident}));
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("a", arr_ty, t.e(.{ .array_lit = .{
            .ty = arr_ty,
            .elems = &[_]*ast.Expr{ t.intLit("1"), t.intLit("2"), t.intLit("3"), t.intLit("4") },
            .span = .{},
        } }), true),
        t.letStmt("sum", i32t, t.intLit("0"), true),
        t.letStmt("i", usz, t.intLit("0"), true),
        t.whileStmt(cond, body),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(sum_ident, t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{.{ .fn_decl = main }});

    var stats = CheckStats{};
    const c = try t.emitProgramStats(f, &stats);
    try t.compileRun(c, "10\n");

    // The only index access `a[i]` is proven in-range by `i < @len(a)`.
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, c, "zrt_check_index("));
    try testing.expectEqual(@as(u64, 2), stats.iter);
    // `emitted` must equal the real check-call sites in the generated C
    // (same regex as benchmarks/safety: check_index/check_slice/arith helpers,
    // excluding neg/rem).
    var actual: u64 = 0;
    for ([_][]const u8{
        "zrt_check_index(", "zrt_check_slice(", "zrt_add_", "zrt_sub_", "zrt_mul_", "zrt_div_", "zrt_shl_", "zrt_shr_",
    }) |needle| {
        actual += @intCast(std.mem.count(u8, c, needle));
    }
    try testing.expectEqual(stats.emitted, actual);
}

test "codegen: dyn dispatch (RFC-0006) — fat pointer, vtables, ?dyn, @sizeOf" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    var ctx = try types.TypeCtx.init(t.alloc);
    _ = try ctx.add(.{ .float = .{ .bits = 64 } });
    _ = try ctx.add(.void);
    var prog = types.Program.init(t.alloc, &ctx);

    const f64t = t.namedTy("f64");
    // interface Shape { fn area(self: &Self) -> f64; fn scale(self: &mut Self, k: f64) -> void; }
    const if_area = t.fnDeclPtr(
        "area",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} }},
        f64t,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    if_area.body = null;
    const if_scale = t.fnDeclPtr(
        "scale",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), true), .is_self = true, .span = .{} },
            .{ .name = "k", .ty = f64t, .span = .{} },
        },
        null,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    if_scale.body = null;
    const shape_iface = t.ifaceDecl("Shape", &[_]*ast.FnDecl{ if_area, if_scale });
    const if_ping = t.fnDeclPtr(
        "ping",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} }},
        null,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    if_ping.body = null;
    const other_iface = t.ifaceDecl("Other", &[_]*ast.FnDecl{if_ping});

    // struct Point { x, y; fn area; fn scale }
    const p_area = t.fnDeclPtr(
        "area",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Point"), false), .is_self = true, .span = .{} }},
        f64t,
        t.block(&[_]*ast.Stmt{
            t.retStmt(t.binary(
                .add,
                t.binary(.mul, t.field(t.selfRef(), "x"), t.field(t.selfRef(), "x")),
                t.binary(.mul, t.field(t.selfRef(), "y"), t.field(t.selfRef(), "y")),
            )),
        }, null),
        &[_][]const u8{},
    );
    const p_scale = t.fnDeclPtr(
        "scale",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Point"), true), .is_self = true, .span = .{} },
            .{ .name = "k", .ty = f64t, .span = .{} },
        },
        null,
        t.block(&[_]*ast.Stmt{
            t.assignStmt(t.field(t.selfRef(), "x"), .assign, t.binary(.mul, t.field(t.selfRef(), "x"), t.ident("k"))),
            t.assignStmt(t.field(t.selfRef(), "y"), .assign, t.binary(.mul, t.field(t.selfRef(), "y"), t.ident("k"))),
        }, null),
        &[_][]const u8{},
    );
    const point_decl = t.structDecl("Point", &[_]ast.FieldDecl{
        .{ .name = "x", .ty = f64t, .span = .{} },
        .{ .name = "y", .ty = f64t, .span = .{} },
    }, &[_]*ast.FnDecl{});

    // struct Circle { r; fn area = r*r; fn scale }
    const c_area = t.fnDeclPtr(
        "area",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Circle"), false), .is_self = true, .span = .{} }},
        f64t,
        t.block(&[_]*ast.Stmt{
            t.retStmt(t.binary(.mul, t.field(t.selfRef(), "r"), t.field(t.selfRef(), "r"))),
        }, null),
        &[_][]const u8{},
    );
    const c_scale = t.fnDeclPtr(
        "scale",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Circle"), true), .is_self = true, .span = .{} },
            .{ .name = "k", .ty = f64t, .span = .{} },
        },
        null,
        t.block(&[_]*ast.Stmt{
            t.assignStmt(t.field(t.selfRef(), "r"), .assign, t.binary(.mul, t.field(t.selfRef(), "r"), t.ident("k"))),
        }, null),
        &[_][]const u8{},
    );
    const circle_decl = t.structDecl("Circle", &[_]ast.FieldDecl{
        .{ .name = "r", .ty = f64t, .span = .{} },
    }, &[_]*ast.FnDecl{});

    // fn idyn(d: dyn Shape) -> dyn Shape { return d; }
    const idyn = t.fnDeclPtr(
        "idyn",
        &[_]ast.Param{.{ .name = "d", .ty = t.namedTy("dyn Shape"), .span = .{} }},
        t.namedTy("dyn Shape"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("d"))}, null),
        &[_][]const u8{},
    );
    // struct Holder { d: dyn Shape }
    const holder_decl = t.structDecl("Holder", &[_]ast.FieldDecl{
        .{ .name = "d", .ty = t.namedTy("dyn Shape"), .span = .{} },
    }, &[_]*ast.FnDecl{});

    // impl Shape for Square — never coerced to dyn, so no vtable may be emitted
    // (§7.4; also avoids -Wunused-const-variable).
    const sq_area = t.fnDeclPtr(
        "area",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Square"), false), .is_self = true, .span = .{} }},
        f64t,
        t.block(&[_]*ast.Stmt{t.retStmt(t.binary(.mul, t.field(t.selfRef(), "s"), t.field(t.selfRef(), "s")))}, null),
        &[_][]const u8{},
    );
    const sq_scale = t.fnDeclPtr(
        "scale",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Square"), true), .is_self = true, .span = .{} },
            .{ .name = "k", .ty = f64t, .span = .{} },
        },
        null,
        t.block(&[_]*ast.Stmt{
            t.assignStmt(t.field(t.selfRef(), "s"), .assign, t.binary(.mul, t.field(t.selfRef(), "s"), t.ident("k"))),
        }, null),
        &[_][]const u8{},
    );
    const square_decl = t.structDecl("Square", &[_]ast.FieldDecl{
        .{ .name = "s", .ty = f64t, .span = .{} },
    }, &[_]*ast.FnDecl{});
    const impl_square = t.implDecl("Shape", "Square", &[_]*ast.FnDecl{ sq_area, sq_scale });

    const impl_point = t.implDecl("Shape", "Point", &[_]*ast.FnDecl{ p_area, p_scale });
    const impl_circle = t.implDecl("Shape", "Circle", &[_]*ast.FnDecl{ c_area, c_scale });

    // interface metadata (declaration-order slots) + impls + dyn usage
    const shape_info = try t.alloc.create(types.InterfaceInfo);
    var shape_methods = std.StringHashMap(*const ast.FnDecl).init(t.alloc);
    try shape_methods.put("area", if_area);
    try shape_methods.put("scale", if_scale);
    shape_info.* = .{ .name = "Shape", .methods = shape_methods, .method_names = &[_][]const u8{ "area", "scale" } };
    try prog.interfaces.put("Shape", shape_info);
    const other_info = try t.alloc.create(types.InterfaceInfo);
    var other_methods = std.StringHashMap(*const ast.FnDecl).init(t.alloc);
    try other_methods.put("ping", if_ping);
    other_info.* = .{ .name = "Other", .methods = other_methods, .method_names = &[_][]const u8{"ping"} };
    try prog.interfaces.put("Other", other_info);
    try prog.impls.append(.{ .interface = "Shape", .target = "Point", .methods = &[_]types.ImplMethod{
        .{ .name = "area", .fn_key = "Point.area" },
        .{ .name = "scale", .fn_key = "Point.scale" },
    } });
    try prog.impls.append(.{ .interface = "Shape", .target = "Square", .methods = &[_]types.ImplMethod{
        .{ .name = "area", .fn_key = "Square.area" },
        .{ .name = "scale", .fn_key = "Square.scale" },
    } });
    try prog.impls.append(.{ .interface = "Shape", .target = "Circle", .methods = &[_]types.ImplMethod{
        .{ .name = "area", .fn_key = "Circle.area" },
        .{ .name = "scale", .fn_key = "Circle.scale" },
    } });
    try prog.dyn_interfaces.put("Shape", {});

    // main: dyn coercion, indirect calls, ?dyn, @sizeOf(dyn Shape)
    const p_ident = t.ident("p");
    const c_ident = t.ident("c");
    const d_ident = t.ident("d");
    const od_ident = t.ident("od");
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("p", null, t.structInit("Point", &[_]ast.FieldInit{
            .{ .name = "x", .value = t.e(.{ .float_lit = .{ .text = "3.0", .span = .{} } }), .span = .{} },
            .{ .name = "y", .value = t.e(.{ .float_lit = .{ .text = "4.0", .span = .{} } }), .span = .{} },
        }), true),
        t.letStmt("d", t.namedTy("dyn Shape"), t.e(.{ .unary = .{ .op = .addr_of, .operand = p_ident, .span = .{} } }), false),
        t.exprStmt(t.builtin("@print_f", &[_]*ast.Expr{t.call(t.field(d_ident, "area"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.call(t.field(d_ident, "scale"), &[_]*ast.Expr{t.e(.{ .float_lit = .{ .text = "2.0", .span = .{} } })})),
        t.exprStmt(t.builtin("@print_f", &[_]*ast.Expr{t.call(t.field(d_ident, "area"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.letStmt("c", null, t.structInit("Circle", &[_]ast.FieldInit{
            .{ .name = "r", .value = t.e(.{ .float_lit = .{ .text = "2.0", .span = .{} } }), .span = .{} },
        }), true),
        t.letStmt("d2", t.namedTy("dyn Shape"), t.e(.{ .unary = .{ .op = .addr_of, .operand = c_ident, .span = .{} } }), false),
        t.exprStmt(t.builtin("@print_f", &[_]*ast.Expr{t.call(t.field(t.ident("d2"), "area"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.letStmt("od", t.optionalTy(t.namedTy("dyn Shape")), t.e(.{ .unary = .{ .op = .addr_of, .operand = p_ident, .span = .{} } }), false),
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = od_ident,
                .capture = "dd",
                .then = t.block(&[_]*ast.Stmt{
                    t.exprStmt(t.builtin("@print_f", &[_]*ast.Expr{t.call(t.field(t.ident("dd"), "area"), &[_]*ast.Expr{})})),
                }, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        // dyn as parameter/return + as a struct field initializer.
        t.letStmt("d3", t.namedTy("dyn Shape"), t.call(t.ident("idyn"), &[_]*ast.Expr{d_ident}), false),
        t.exprStmt(t.builtin("@print_f", &[_]*ast.Expr{t.call(t.field(t.ident("d3"), "area"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.letStmt("h", null, t.structInit("Holder", &[_]ast.FieldInit{
            .{ .name = "d", .value = t.e(.{ .unary = .{ .op = .addr_of, .operand = p_ident, .span = .{} } }), .span = .{} },
        }), false),
        t.exprStmt(t.builtin("@print_f", &[_]*ast.Expr{t.call(t.field(t.field(t.ident("h"), "d"), "area"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_u", &[_]*ast.Expr{t.cast(
            t.builtin("@sizeOf", &[_]*ast.Expr{t.ident("dyn Shape")}),
            t.namedTy("u64"),
        )})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .interface_decl = shape_iface },
        .{ .interface_decl = other_iface },
        .{ .struct_decl = point_decl },
        .{ .struct_decl = circle_decl },
        .{ .struct_decl = square_decl },
        .{ .struct_decl = holder_decl },
        .{ .impl_decl = impl_point },
        .{ .impl_decl = impl_square },
        .{ .impl_decl = impl_circle },
        .{ .fn_decl = idyn },
        .{ .fn_decl = main },
    });

    const c = try t.emitProgramWithProgram(f, &prog);
    // dyn ABI: fat pointer + versioned vtable type, slots in declaration order.
    try testing.expect(std.mem.indexOf(u8, c, "typedef struct z_dyn_Shape { void* ptr; const z_vt_Shape* vt; } z_dyn_Shape;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "double (*slot0)(void*);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void (*slot1)(void*, double);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "uint32_t vt_version;") != null);
    // One vtable + thunks per impl; both impls present exactly once.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "static const z_vt_Shape z_vt_Shape_Point = {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "static const z_vt_Shape z_vt_Shape_Circle = {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "static double z_vt_Shape_Point_area(void* self) {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "static void z_vt_Shape_Circle_scale(void* self, double a0) {"));
    // Indirect calls through the vtable with slot indices from method_names.
    try testing.expect(std.mem.indexOf(u8, c, "vt->slot0") != null);
    try testing.expect(std.mem.indexOf(u8, c, "vt->slot1") != null);
    // Coercion produces a fat pointer.
    try testing.expect(std.mem.indexOf(u8, c, "&z_vt_Shape_Point }") != null);
    // §7.4: interface "Other" not used behind dyn -> no dyn/vtable code.
    try testing.expect(std.mem.indexOf(u8, c, "z_dyn_Other") == null);
    try testing.expect(std.mem.indexOf(u8, c, "z_vt_Other") == null);
    // Used-only: Square implements Shape but is never coerced -> no vtable/thunk.
    try testing.expect(std.mem.indexOf(u8, c, "z_vt_Shape_Square") == null);
    try testing.expect(std.mem.indexOf(u8, c, "z_vt_Shape_Circle") != null);

    // dyn parameters/returns and dyn struct fields lower to the same fat pointer.
    try testing.expect(std.mem.indexOf(u8, c, "z_dyn_Shape z_idyn(z_dyn_Shape d)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_dyn_Shape d;") != null); // Holder field
    try t.compileRun(c, "25\n100\n4\n100\n100\n100\n16\n");
}

test "codegen: RFC-0007 explicit type args — @sizeOf(Type), explicit init, turbofish dedupe, generic method" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();

    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const str_id = try ctx.add(.str);
    _ = try ctx.add(.void);
    const box_i32_id = try ctx.add(.{ .named = "Box$i32" });
    const self_ptr_i32 = try ctx.add(.{ .ptr = .{ .child = box_i32_id, .mutable = false } });
    var prog = types.Program.init(t.alloc, &ctx);

    const f64t = t.namedTy("f64");
    // interface Shape { fn area(self: &Self) -> f64; } — used only for @sizeOf(dyn Shape).
    const if_area = t.fnDeclPtr(
        "area",
        &[_]ast.Param{.{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} }},
        f64t,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    if_area.body = null;
    const shape_iface = t.ifaceDecl("Shape", &[_]*ast.FnDecl{if_area});
    const shape_info = try t.alloc.create(types.InterfaceInfo);
    var shape_methods = std.StringHashMap(*const ast.FnDecl).init(t.alloc);
    try shape_methods.put("area", if_area);
    shape_info.* = .{ .name = "Shape", .methods = shape_methods, .method_names = &[_][]const u8{"area"} };
    try prog.interfaces.put("Shape", shape_info);
    try prog.dyn_interfaces.put("Shape", {});

    // ---- generic Box<T> with a *generic method* with<U> (must not be emitted
    // as a plain aggregate method: it is monomorphized separately).
    const with_tmpl = t.fnDeclPtr(
        "with",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Box"), false), .is_self = true, .span = .{} },
            .{ .name = "other", .ty = t.namedTy("U"), .span = .{} },
        },
        t.namedTy("U"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("other"))}, null),
        &[_][]const u8{},
    );
    with_tmpl.generics = &[_]ast.GenericParam{.{ .name = "U" }};
    const box_decl = t.structDecl("Box", &[_]ast.FieldDecl{
        .{ .name = "value", .ty = t.namedTy("T"), .span = .{} },
    }, &[_]*ast.FnDecl{with_tmpl});
    box_decl.generics = &[_]ast.GenericParam{.{ .name = "T" }};
    try prog.aggregates.put("Box$i32", try t.aggInfo("Box$i32", &[_]types.FieldInfo{
        .{ .name = "value", .ty = i32_id, .public = true },
    }, &[_]TestMethod{
        .{ .name = "with", .decl = with_tmpl },
    }));

    // ---- instantiated method clone: Box$i32.with$str
    const with_str = t.fnDeclPtr(
        "with",
        &[_]ast.Param{
            .{ .name = "self", .ty = t.ptrTy(t.namedTy("Box$i32"), false), .is_self = true, .span = .{} },
            .{ .name = "other", .ty = t.namedTy("str"), .span = .{} },
        },
        t.namedTy("str"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("other"))}, null),
        &[_][]const u8{},
    );
    try prog.fn_sigs.put("Box$i32.with$str", .{
        .name = "Box$i32.with$str",
        .params = &[_]types.ParamInfo{
            .{ .name = "self", .ty = self_ptr_i32, .mutable = false },
            .{ .name = "other", .ty = str_id, .mutable = false },
        },
        .ret = str_id,
        .decl = with_str,
    });

    // ---- generic fn id<T>(x: T) -> T with its i32 instance (turbofish + inferred)
    const id_tmpl = t.fnDeclPtr(
        "id",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("T"), .span = .{} }},
        t.namedTy("T"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null),
        &[_][]const u8{},
    );
    id_tmpl.generics = &[_]ast.GenericParam{.{ .name = "T" }};
    const id_i32 = t.fnDeclPtr(
        "id",
        &[_]ast.Param{.{ .name = "x", .ty = t.namedTy("i32"), .span = .{} }},
        t.namedTy("i32"),
        t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null),
        &[_][]const u8{},
    );
    try prog.fn_sigs.put("id$i32", .{
        .name = "id$i32",
        .params = &[_]types.ParamInfo{.{ .name = "x", .ty = i32_id, .mutable = false }},
        .ret = i32_id,
        .decl = id_i32,
    });

    try prog.instantiations.append(.{ .base_name = "Box", .kind = .aggregate, .type_args = &[_]types.TypeId{i32_id}, .type_names = &[_][]const u8{"i32"}, .mangled = "Box$i32", .struct_decl = box_decl });
    try prog.instantiations.append(.{ .base_name = "Box$i32.with", .kind = .func, .type_args = &[_]types.TypeId{ i32_id, str_id }, .type_names = &[_][]const u8{ "i32", "str" }, .mangled = "Box$i32.with$str", .fn_decl = with_str });
    try prog.instantiations.append(.{ .base_name = "id", .kind = .func, .type_args = &[_]types.TypeId{i32_id}, .type_names = &[_][]const u8{"i32"}, .mangled = "id$i32", .fn_decl = id_i32 });

    // ---- main
    const b_ident = t.ident("b");
    const id1 = t.callExplicit(t.ident("id"), &[_]*ast.TypeRef{t.namedTy("i32")}, &[_]*ast.Expr{t.intLit("5")});
    const id2 = t.call(t.ident("id"), &[_]*ast.Expr{t.intLit("6")});
    try prog.call_mangled.put(id1, "id$i32");
    try prog.call_mangled.put(id2, "id$i32");
    const with_call = t.call(t.field(b_ident, "with"), &[_]*ast.Expr{t.strLit("x")});
    try prog.call_mangled.put(with_call, "Box$i32.with$str");
    const main_body = t.block(&[_]*ast.Stmt{
        // Explicit type arguments on the literal, no expected type (RFC-0007).
        t.letStmt("b", null, t.structInitExplicit("Box", &[_]*ast.TypeRef{t.namedTy("i32")}, &[_]ast.FieldInit{
            .{ .name = "value", .value = t.intLit("7"), .span = .{} },
        }), true),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.field(b_ident, "value"), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{with_call})),
        // @sizeOf(type_arg): scalar, array, dyn fat pointer.
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.builtinTypeArg("@sizeOf", t.namedTy("i32"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.builtinTypeArg("@sizeOf", t.arrayTy(16, t.namedTy("i32")), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.builtinTypeArg("@sizeOf", t.namedTy("dyn Shape"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        // Turbofish and inferred calls share the same mangled instance.
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(id1, t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(id2, t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .interface_decl = shape_iface },
        .{ .fn_decl = id_tmpl },
        .{ .fn_decl = main },
    });

    const c = try t.emitProgramWithProgram(f, &prog);
    // @sizeOf(type_arg) lowers through cType.
    try testing.expect(std.mem.indexOf(u8, c, "sizeof(int32_t)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "sizeof(za16_") != null);
    try testing.expect(std.mem.indexOf(u8, c, "sizeof(z_dyn_Shape)") != null);
    // Explicit struct init resolves the instance type without an annotation.
    try testing.expect(std.mem.indexOf(u8, c, "(z_g_Box_i32){.value = 7}") != null);
    // Turbofish and inferred calls use one shared C instance: 1 proto + 1 def + 2 calls.
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, c, "z_g_id_i32("));
    // Generic method instantiation: C name sanitizes '.' / '$' to '_'.
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Box_i32_with_str(") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Box_i32_with_str(&(") != null);
    // The generic base declaration itself must not be emitted.
    try testing.expect(std.mem.indexOf(u8, c, "struct z_Box {") == null);

    try t.compileRun(c, "7\nx\n4\n64\n16\n5\n6\n");
}

test "codegen: RFC-0009 scope/spawn/detach emit — enter/leave pairing, cancel-before-defer, thunks" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const err_void = t.errUnionTy(t.namedTy("void"));

    const worker = t.fnDeclPtr(
        "worker",
        &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }},
        err_void,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    const spawn_worker = t.call(t.ident("worker"), &[_]*ast.Expr{t.intLit("1")});
    const spawn_worker2 = t.call(t.ident("worker"), &[_]*ast.Expr{t.intLit("2")});
    const detach_worker = t.call(t.ident("worker"), &[_]*ast.Expr{t.intLit("3")});

    // fn early() -> !void { scope { spawn worker(1); return; } }
    const early = t.fnDeclPtr(
        "early",
        &[_]ast.Param{},
        err_void,
        t.block(&[_]*ast.Stmt{
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.spawnStmt(spawn_worker, false),
                t.retStmt(null),
            }, null))),
        }, null),
        &[_][]const u8{},
    );
    // fn nested() -> !void { scope { spawn worker(1); scope { spawn worker(2); } } }
    const nested = t.fnDeclPtr(
        "nested",
        &[_]ast.Param{},
        err_void,
        t.block(&[_]*ast.Stmt{
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.spawnStmt(spawn_worker, false),
                t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                    t.spawnStmt(spawn_worker2, false),
                }, null))),
            }, null))),
        }, null),
        &[_][]const u8{},
    );
    // fn main() -> !void { scope { spawn worker(1); spawn worker(2); } detach worker(3); }
    const main = t.fnDeclPtr(
        "main",
        &[_]ast.Param{},
        err_void,
        t.block(&[_]*ast.Stmt{
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.spawnStmt(spawn_worker, false),
                t.spawnStmt(spawn_worker2, false),
            }, null))),
            t.spawnStmt(detach_worker, true),
        }, null),
        &[_][]const u8{},
    );
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = worker },
        .{ .fn_decl = early },
        .{ .fn_decl = nested },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    // Scope lifecycle: one enter per scope (4 total); every enter has at least
    // one leave on both the normal and the error-propagation paths.
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, c, "zrt_scope_enter()"));
    try testing.expect(std.mem.count(u8, c, "zrt_scope_leave(") >= 4);
    try testing.expect(std.mem.indexOf(u8, c, "zrt_spawn(z_sc_") != null);
    // Early exit: cancel must be emitted before the leave and before the return.
    const cancel_i = std.mem.indexOf(u8, c, "zrt_scope_cancel(z_sc_") orelse return error.TestUnexpectedResult;
    const after = c[cancel_i..];
    const leave_rel = std.mem.indexOf(u8, after, "zrt_scope_leave(") orelse return error.TestUnexpectedResult;
    const ret_rel = std.mem.indexOf(u8, after, "return") orelse return error.TestUnexpectedResult;
    try testing.expect(leave_rel < ret_rel);
    // Detach path and per-site args struct + thunk.
    try testing.expect(std.mem.indexOf(u8, c, "zrt_detach_spawn(") != null);
    try testing.expect(std.mem.count(u8, c, "typedef struct z_spawn_args_") == 6);
    try testing.expect(std.mem.count(u8, c, "static void* z_spawnthunk_") == 12); // proto + def per site
    // Fallible callee: thunk returns the low-32 error code.
    try testing.expect(std.mem.indexOf(u8, c, "return (void*)(uintptr_t)z_r.err;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "char _z_pad;") == null); // all sites carry args
}

test "codegen: RFC-0009 concurrency e2e — spawn join sum, nested scope, detach, cancellation" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    // Skip until the concurrency runtime API is present.
    {
        const hdr = std.fs.cwd().readFileAlloc(t.alloc, "runtime/zrt.h", 4 * 1024 * 1024) catch return error.SkipZigTest;
        if (std.mem.indexOf(u8, hdr, "zrt_scope_enter") == null) return error.SkipZigTest;
    }
    const i32t = t.namedTy("i32");
    const err_void = t.errUnionTy(t.namedTy("void"));
    const ptr_i32 = t.ptrTy(i32t, true);

    const atomic_add = t.fnDeclPtr(
        "zrt_atomic_i32_add",
        &[_]ast.Param{
            .{ .name = "p", .ty = ptr_i32, .span = .{} },
            .{ .name = "d", .ty = i32t, .span = .{} },
        },
        i32t,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    atomic_add.is_extern = true;
    atomic_add.body = null;
    const atomic_load = t.fnDeclPtr(
        "zrt_atomic_i32_load",
        &[_]ast.Param{.{ .name = "p", .ty = ptr_i32, .span = .{} }},
        i32t,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    atomic_load.is_extern = true;
    atomic_load.body = null;
    const check_cancelled = t.fnDeclPtr(
        "zrt_check_cancelled",
        &[_]ast.Param{},
        i32t,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    check_cancelled.is_extern = true;
    check_cancelled.body = null;

    const addr = struct {
        fn of(tb: *TestBuilder, name: []const u8) *ast.Expr {
            return tb.e(.{ .unary = .{ .op = .addr_of, .operand = tb.ident(name), .span = .{} } });
        }
    };
    const worker = t.fnDeclPtr(
        "worker",
        &[_]ast.Param{
            .{ .name = "counter", .ty = ptr_i32, .span = .{} },
            .{ .name = "n", .ty = i32t, .span = .{} },
        },
        err_void,
        t.block(&[_]*ast.Stmt{
            t.letStmt("i", i32t, t.intLit("0"), true),
            t.whileStmt(
                t.binary(.lt, t.ident("i"), t.ident("n")),
                t.block(&[_]*ast.Stmt{
                    t.exprStmt(t.call(t.ident("zrt_atomic_i32_add"), &[_]*ast.Expr{ t.ident("counter"), t.intLit("1") })),
                    t.assignStmt(t.ident("i"), .add, t.intLit("1")),
                }, null),
            ),
            t.retStmt(null),
        }, null),
        &[_][]const u8{},
    );
    const chk = t.fnDeclPtr(
        "chk_cancel",
        &[_]ast.Param{.{ .name = "flag", .ty = ptr_i32, .span = .{} }},
        err_void,
        t.block(&[_]*ast.Stmt{
            t.whileStmt(t.boolLit(true), t.block(&[_]*ast.Stmt{
                t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
                    .branches = &[_]ast.IfExpr.Branch{.{
                        .cond = t.binary(.ne, t.call(t.ident("zrt_check_cancelled"), &[_]*ast.Expr{}), t.intLit("0")),
                        .capture = null,
                        .then = t.block(&[_]*ast.Stmt{
                            t.exprStmt(t.call(t.ident("zrt_atomic_i32_add"), &[_]*ast.Expr{ t.ident("flag"), t.intLit("1") })),
                            t.retStmt(null),
                        }, null),
                    }},
                    .else_block = null,
                    .span = .{},
                }) })),
            }, null)),
            t.retStmt(null),
        }, null),
        &[_][]const u8{},
    );
    // fn cancellable(flag: &i32) -> !void { scope { spawn chk_cancel(flag); return error.boom; } }
    const cancellable = t.fnDeclPtr(
        "cancellable",
        &[_]ast.Param{.{ .name = "flag", .ty = ptr_i32, .span = .{} }},
        err_void,
        t.block(&[_]*ast.Stmt{
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.spawnStmt(t.call(t.ident("chk_cancel"), &[_]*ast.Expr{t.ident("flag")}), false),
                t.retStmt(t.ident("error.boom")),
            }, null))),
        }, null),
        &[_][]const u8{},
    );
    const detach_job = t.fnDeclPtr(
        "detach_job",
        &[_]ast.Param{.{ .name = "flag", .ty = ptr_i32, .span = .{} }},
        null,
        t.block(&[_]*ast.Stmt{
            t.exprStmt(t.call(t.ident("zrt_atomic_i32_add"), &[_]*ast.Expr{ t.ident("flag"), t.intLit("1") })),
        }, null),
        &[_][]const u8{},
    );
    const main = t.fnDeclPtr(
        "main",
        &[_]ast.Param{},
        err_void,
        t.block(&[_]*ast.Stmt{
            // 1) 2 workers x 100 atomic adds -> join before scope ends.
            t.letStmt("counter", i32t, t.intLit("0"), true),
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.spawnStmt(t.call(t.ident("worker"), &[_]*ast.Expr{ addr.of(&t, "counter"), t.intLit("100") }), false),
                t.spawnStmt(t.call(t.ident("worker"), &[_]*ast.Expr{ addr.of(&t, "counter"), t.intLit("100") }), false),
            }, null))),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("counter"), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // 2) nested scopes add 5 + 7.
            t.letStmt("c2", i32t, t.intLit("0"), true),
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                    t.spawnStmt(t.call(t.ident("worker"), &[_]*ast.Expr{ addr.of(&t, "c2"), t.intLit("5") }), false),
                }, null))),
                t.spawnStmt(t.call(t.ident("worker"), &[_]*ast.Expr{ addr.of(&t, "c2"), t.intLit("7") }), false),
            }, null))),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("c2"), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // 3) detach sets a flag; parent spins (bounded) until observed.
            t.letStmt("flag", i32t, t.intLit("0"), true),
            t.spawnStmt(t.call(t.ident("detach_job"), &[_]*ast.Expr{addr.of(&t, "flag")}), true),
            t.letStmt("spins", i32t, t.intLit("0"), true),
            t.whileStmt(
                t.binary(
                    .and_,
                    t.binary(.eq, t.call(t.ident("zrt_atomic_i32_load"), &[_]*ast.Expr{addr.of(&t, "flag")}), t.intLit("0")),
                    t.binary(.lt, t.ident("spins"), t.intLit("50000000")),
                ),
                t.block(&[_]*ast.Stmt{t.assignStmt(t.ident("spins"), .add, t.intLit("1"))}, null),
            ),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("zrt_atomic_i32_load"), &[_]*ast.Expr{addr.of(&t, "flag")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // 4) cancellation: scope body returns error; child observes cancelled.
            t.letStmt("cflag", i32t, t.intLit("0"), true),
            t.exprStmt(t.e(.{ .catch_expr = .{
                .operand = t.call(t.ident("cancellable"), &[_]*ast.Expr{addr.of(&t, "cflag")}),
                .binding = null,
                .handler = t.e(.{ .block = t.block(&[_]*ast.Stmt{}, null) }),
                .span = .{},
            } })),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("zrt_atomic_i32_load"), &[_]*ast.Expr{addr.of(&t, "cflag")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        }, null),
        &[_][]const u8{},
    );
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = atomic_add },
        .{ .fn_decl = atomic_load },
        .{ .fn_decl = check_cancelled },
        .{ .fn_decl = worker },
        .{ .fn_decl = chk },
        .{ .fn_decl = cancellable },
        .{ .fn_decl = detach_job },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    try t.compileRun(c, "200\n12\n1\n1\n");
}

test "codegen: RFC-0009 break/continue crossing a scope cancel+join first" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const err_void = t.errUnionTy(t.namedTy("void"));
    const worker = t.fnDeclPtr(
        "worker",
        &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }},
        err_void,
        t.block(&[_]*ast.Stmt{}, null),
        &[_][]const u8{},
    );
    const spawn1 = t.call(t.ident("worker"), &[_]*ast.Expr{t.intLit("1")});
    // fn loop_exit() -> !void { var i = 0; while (i<3) { scope { spawn worker(1); break; } i+=1; }
    //                         while (i<6) { scope { spawn worker(1); continue; } i+=1; } }
    const fn_ = t.fnDeclPtr(
        "loop_exit",
        &[_]ast.Param{},
        err_void,
        t.block(&[_]*ast.Stmt{
            t.letStmt("i", i32t, t.intLit("0"), true),
            t.whileStmt(t.binary(.lt, t.ident("i"), t.intLit("3")), t.block(&[_]*ast.Stmt{
                t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                    t.spawnStmt(spawn1, false),
                    t.s(ast.Stmt{ .break_stmt = .{ .span = .{} } }),
                }, null))),
                t.assignStmt(t.ident("i"), .add, t.intLit("1")),
            }, null)),
            t.whileStmt(t.binary(.lt, t.ident("i"), t.intLit("6")), t.block(&[_]*ast.Stmt{
                t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                    t.spawnStmt(spawn1, false),
                    t.s(ast.Stmt{ .continue_stmt = .{ .span = .{} } }),
                }, null))),
                t.assignStmt(t.ident("i"), .add, t.intLit("1")),
            }, null)),
        }, null),
        &[_][]const u8{},
    );
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, err_void, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.call(t.ident("loop_exit"), &[_]*ast.Expr{})),
    }, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = worker },
        .{ .fn_decl = fn_ },
        .{ .fn_decl = main },
    }));
    // Every break/continue that jumps out of a scope must be preceded by cancel
    // and join (the runtime scope handle is visible in the generated text).
    inline for ([_][]const u8{ "break;", "continue;" }) |exit_kw| {
        const exit_i = std.mem.indexOf(u8, c, exit_kw) orelse return error.TestUnexpectedResult;
        const before = c[0..exit_i];
        const cancel_i = std.mem.lastIndexOf(u8, before, "zrt_scope_cancel(") orelse return error.TestUnexpectedResult;
        const leave_i = std.mem.lastIndexOf(u8, before, "zrt_scope_leave(") orelse return error.TestUnexpectedResult;
        try testing.expect(cancel_i < leave_i);
    }
}

test "codegen: RFC-0010 channels e2e — scope+spawn producer/consumer via zrt_chan_*" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    {
        const hdr = std.fs.cwd().readFileAlloc(t.alloc, "runtime/zrt.h", 4 * 1024 * 1024) catch return error.SkipZigTest;
        if (std.mem.indexOf(u8, hdr, "zrt_chan_new") == null) return error.SkipZigTest;
    }
    const i32t = t.namedTy("i32");
    const u64t = t.namedTy("u64");
    const uszt = t.namedTy("usize");
    const u8t = t.namedTy("u8");
    const u8p = t.ptrTy(u8t, true);
    const ptr_i32 = t.ptrTy(i32t, true);
    const voidt = t.namedTy("void");

    const externFn = struct {
        fn decl(tb: *TestBuilder, name: []const u8, params: []const ast.Param, ret: ?*ast.TypeRef) *ast.FnDecl {
            const f = tb.fnDeclPtr(name, params, ret, tb.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
            f.is_extern = true;
            f.body = null;
            return f;
        }
    };
    const chan_new = externFn.decl(&t, "zrt_chan_new", &[_]ast.Param{
        .{ .name = "elem_size", .ty = uszt, .span = .{} },
        .{ .name = "cap", .ty = uszt, .span = .{} },
    }, u64t);
    const chan_send = externFn.decl(&t, "zrt_chan_send", &[_]ast.Param{
        .{ .name = "ch", .ty = u64t, .span = .{} },
        .{ .name = "elem", .ty = u8p, .span = .{} },
    }, i32t);
    const chan_recv = externFn.decl(&t, "zrt_chan_recv", &[_]ast.Param{
        .{ .name = "ch", .ty = u64t, .span = .{} },
        .{ .name = "out", .ty = u8p, .span = .{} },
    }, i32t);
    const chan_close = externFn.decl(&t, "zrt_chan_close", &[_]ast.Param{.{ .name = "ch", .ty = u64t, .span = .{} }}, voidt);
    const chan_free = externFn.decl(&t, "zrt_chan_free", &[_]ast.Param{.{ .name = "ch", .ty = u64t, .span = .{} }}, voidt);
    const atomic_add = externFn.decl(&t, "zrt_atomic_i32_add", &[_]ast.Param{
        .{ .name = "p", .ty = ptr_i32, .span = .{} },
        .{ .name = "d", .ty = i32t, .span = .{} },
    }, i32t);

    const addr = struct {
        fn of(tb: *TestBuilder, e: *ast.Expr) *ast.Expr {
            return tb.e(.{ .unary = .{ .op = .addr_of, .operand = e, .span = .{} } });
        }
    };
    // fn producer(ch: u64) -> void { var i=0; while (i<3) { var v: i32 = i; _=send(ch, &v as *mut u8); i+=1; } }
    const producer = t.fnDeclPtr(
        "producer",
        &[_]ast.Param{.{ .name = "ch", .ty = u64t, .span = .{} }},
        null,
        t.block(&[_]*ast.Stmt{
            t.letStmt("i", i32t, t.intLit("0"), true),
            t.whileStmt(t.binary(.lt, t.ident("i"), t.intLit("3")), t.block(&[_]*ast.Stmt{
                t.letStmt("v", i32t, t.ident("i"), true),
                t.exprStmt(t.call(t.ident("zrt_chan_send"), &[_]*ast.Expr{
                    t.ident("ch"),
                    t.cast(addr.of(&t, t.ident("v")), u8p),
                })),
                t.assignStmt(t.ident("i"), .add, t.intLit("1")),
            }, null)),
        }, null),
        &[_][]const u8{},
    );
    // fn consumer(ch: u64, sum: &i32) -> void { var i=0; while (i<3) { var out: i32 = 0; _=recv(ch, &out as *mut u8); _=atomic_add(sum, out); i+=1; } }
    const consumer = t.fnDeclPtr(
        "consumer",
        &[_]ast.Param{
            .{ .name = "ch", .ty = u64t, .span = .{} },
            .{ .name = "sum", .ty = ptr_i32, .span = .{} },
        },
        null,
        t.block(&[_]*ast.Stmt{
            t.letStmt("i", i32t, t.intLit("0"), true),
            t.whileStmt(t.binary(.lt, t.ident("i"), t.intLit("3")), t.block(&[_]*ast.Stmt{
                t.letStmt("out", i32t, t.intLit("0"), true),
                t.exprStmt(t.call(t.ident("zrt_chan_recv"), &[_]*ast.Expr{
                    t.ident("ch"),
                    t.cast(addr.of(&t, t.ident("out")), u8p),
                })),
                t.exprStmt(t.call(t.ident("zrt_atomic_i32_add"), &[_]*ast.Expr{ t.ident("sum"), t.ident("out") })),
                t.assignStmt(t.ident("i"), .add, t.intLit("1")),
            }, null)),
        }, null),
        &[_][]const u8{},
    );
    const main = t.fnDeclPtr(
        "main",
        &[_]ast.Param{},
        t.errUnionTy(voidt),
        t.block(&[_]*ast.Stmt{
            t.letStmt("ch", u64t, t.call(t.ident("zrt_chan_new"), &[_]*ast.Expr{ t.intLit("4"), t.intLit("2") }), true),
            t.letStmt("sum", i32t, t.intLit("0"), true),
            t.exprStmt(t.scopeExpr(t.block(&[_]*ast.Stmt{
                t.spawnStmt(t.call(t.ident("producer"), &[_]*ast.Expr{t.ident("ch")}), false),
                t.spawnStmt(t.call(t.ident("consumer"), &[_]*ast.Expr{ t.ident("ch"), addr.of(&t, t.ident("sum")) }), false),
            }, null))),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.ident("sum"), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            t.exprStmt(t.call(t.ident("zrt_chan_close"), &[_]*ast.Expr{t.ident("ch")})),
            t.exprStmt(t.call(t.ident("zrt_chan_free"), &[_]*ast.Expr{t.ident("ch")})),
        }, null),
        &[_][]const u8{},
    );
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = chan_new },
        .{ .fn_decl = chan_send },
        .{ .fn_decl = chan_recv },
        .{ .fn_decl = chan_close },
        .{ .fn_decl = chan_free },
        .{ .fn_decl = atomic_add },
        .{ .fn_decl = producer },
        .{ .fn_decl = consumer },
        .{ .fn_decl = main },
    }));
    try t.compileRun(c, "3\n");
}

test "codegen: RFC-0011 function pointers — let/param/field/array, extern callbacks, fn<->ptr casts" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const u64t = t.namedTy("u64");
    const u8t = t.namedTy("u8");
    const voidt = t.namedTy("void");
    const raw_u8 = t.rawPtrTy(u8t, true);
    const fn_ii = t.funcTyRef(&[_]*ast.TypeRef{i32t}, i32t);
    const fn_http = t.funcTyRef(&[_]*ast.TypeRef{ u64t, u64t, raw_u8 }, i32t);

    const externFn = struct {
        fn decl(tb: *TestBuilder, name: []const u8, params: []const ast.Param, ret: ?*ast.TypeRef) *ast.FnDecl {
            const f = tb.fnDeclPtr(name, params, ret, tb.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
            f.is_extern = true;
            f.body = null;
            return f;
        }
    };
    const test_apply = externFn.decl(&t, "test_apply", &[_]ast.Param{
        .{ .name = "f", .ty = fn_ii, .span = .{} },
        .{ .name = "x", .ty = i32t, .span = .{} },
    }, i32t);
    const test_store = externFn.decl(&t, "test_store", &[_]ast.Param{.{ .name = "p", .ty = raw_u8, .span = .{} }}, voidt);
    const test_stored = externFn.decl(&t, "test_stored", &[_]ast.Param{}, raw_u8);
    const test_apply_stored = externFn.decl(&t, "test_apply_stored", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, i32t);
    const test_run = externFn.decl(&t, "test_run", &[_]ast.Param{
        .{ .name = "srv", .ty = u64t, .span = .{} },
        .{ .name = "handler", .ty = fn_http, .span = .{} },
        .{ .name = "user", .ty = raw_u8, .span = .{} },
    }, i32t);

    const add1 = t.fnDeclPtr("add1", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.binary(.add, t.ident("x"), t.intLit("1")))}, null), &[_][]const u8{});
    const triple = t.fnDeclPtr("triple", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.binary(.mul, t.ident("x"), t.intLit("3")))}, null), &[_][]const u8{});
    const http_handler = t.fnDeclPtr("http_handler", &[_]ast.Param{
        .{ .name = "req", .ty = u64t, .span = .{} },
        .{ .name = "res", .ty = u64t, .span = .{} },
        .{ .name = "user", .ty = raw_u8, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.intLit("44"))}, null), &[_][]const u8{});
    const handler_decl = t.structDecl("Handler", &[_]ast.FieldDecl{
        .{ .name = "cb", .ty = fn_ii, .span = .{} },
    }, &[_]*ast.FnDecl{});

    const unsafe = struct {
        fn block(tb: *TestBuilder, stmts: []const *ast.Stmt) *ast.Expr {
            return tb.e(.{ .unsafe_block = .{ .block = tb.block(stmts, null), .span = .{} } });
        }
    };
    const h_ident = t.ident("h");
    const main = t.fnDeclPtr(
        "main",
        &[_]ast.Param{},
        t.errUnionTy(voidt),
        t.block(&[_]*ast.Stmt{
            // let g: fn(i32)->i32 = add1; g(5)
            t.letStmt("g", fn_ii, t.ident("add1"), false),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("g"), &[_]*ast.Expr{t.intLit("5")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // array of fn pointers: [2]fn(i32)->i32 { add1, triple }
            t.letStmt("fns", t.arrayTy(2, fn_ii), t.e(.{ .array_lit = .{
                .ty = t.arrayTy(2, fn_ii),
                .elems = &[_]*ast.Expr{ t.ident("add1"), t.ident("triple") },
                .span = .{},
            } }), false),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.index(t.ident("fns"), t.intLit("0")), &[_]*ast.Expr{t.intLit("5")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@print", &[_]*ast.Expr{t.strLit(",")})),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.index(t.ident("fns"), t.intLit("1")), &[_]*ast.Expr{t.intLit("5")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // struct field handler: init / call / reassign
            t.letStmt("h", null, t.structInit("Handler", &[_]ast.FieldInit{
                .{ .name = "cb", .value = t.ident("triple"), .span = .{} },
            }), true),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.field(h_ident, "cb"), &[_]*ast.Expr{t.intLit("6")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            t.assignStmt(t.field(h_ident, "cb"), .assign, t.ident("add1")),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.field(h_ident, "cb"), &[_]*ast.Expr{t.intLit("6")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // named function passed to extern callback (real C invocation)
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("test_apply"), &[_]*ast.Expr{ t.ident("add1"), t.intLit("9") }), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // fn -> *mut u8 -> store in C -> call from C
            t.exprStmt(unsafe.block(&t, &[_]*ast.Stmt{
                t.exprStmt(t.call(t.ident("test_store"), &[_]*ast.Expr{t.cast(t.ident("add1"), raw_u8)})),
            })),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("test_apply_stored"), &[_]*ast.Expr{t.intLit("5")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // *mut u8 -> fn pointer (C returns the saved user pointer) -> indirect call
            t.letStmt("rr", fn_ii, t.cast(t.call(t.ident("test_stored"), &[_]*ast.Expr{}), fn_ii), false),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("rr"), &[_]*ast.Expr{t.intLit("7")}), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
            // HTTP-style extern callback: pass named handler + user context pointer.
            t.letStmt("u", i32t, t.intLit("0"), true),
            t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("test_run"), &[_]*ast.Expr{
                t.intLit("1"),
                t.ident("http_handler"),
                t.cast(t.e(.{ .unary = .{
                    .op = .addr_of_mut,
                    .operand = t.ident("u"),
                    .span = .{},
                } }), raw_u8),
            }), t.namedTy("i64"))})),
            t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        }, null),
        &[_][]const u8{},
    );
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = test_apply },
        .{ .fn_decl = test_store },
        .{ .fn_decl = test_stored },
        .{ .fn_decl = test_apply_stored },
        .{ .fn_decl = test_run },
        .{ .fn_decl = add1 },
        .{ .fn_decl = triple },
        .{ .fn_decl = http_handler },
        .{ .struct_decl = handler_decl },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    // Function values are plain C function names / function-pointer fields.
    try testing.expect(std.mem.indexOf(u8, c, "int32_t (*g)(int32_t) = z_add1;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "int32_t (*cb)(int32_t);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "int32_t (*handler)(uint64_t, uint64_t, uint8_t*)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "(uintptr_t)(z_add1)") != null);
    const extra_c =
        \\#include <stdint.h>
        \\typedef int (*zrt_http_handler_t)(uint64_t, uint64_t, uint8_t*);
        \\int32_t test_apply(int32_t (*f)(int32_t), int32_t x) { return f(x); }
        \\static uint8_t* g_user;
        \\void test_store(uint8_t* p) { g_user = p; }
        \\uint8_t* test_stored(void) { return g_user; }
        \\int32_t test_apply_stored(int32_t x) {
        \\    int32_t (*f)(int32_t) = (int32_t (*)(int32_t))(uintptr_t)g_user;
        \\    return f(x);
        \\}
        \\int32_t test_run(uint64_t srv, zrt_http_handler_t h, uint8_t* user) {
        \\    (void)srv; (void)user;
        \\    return h(srv, 0, user);
        \\}
    ;
    try t.compileRunFiles(c, "6\n6,15\n18\n7\n10\n6\n8\n44\n", &[_][]const u8{extra_c});
}

test "codegen: wildcard `let _ = expr;` never declares a C variable" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const side = t.fnDeclPtr("side", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("x"))}, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{
        t.letStmt("_", null, t.call(t.ident("side"), &[_]*ast.Expr{t.intLit("1")}), false),
        t.letStmt("_", null, t.call(t.ident("side"), &[_]*ast.Expr{t.intLit("2")}), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.intLit("0")})),
    }, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = side },
        .{ .fn_decl = main },
    }));
    try testing.expect(std.mem.indexOf(u8, c, "int32_t _") == null);
    try testing.expect(std.mem.indexOf(u8, c, "(void)(z_side(1));") != null);
    try testing.expect(std.mem.indexOf(u8, c, "(void)(z_side(2));") != null);
    try t.compileRun(c, "0");
}

test "codegen: RFC-0013 test-mode — should_panic/ignore/bench/filter/summary structure" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const voidt = t.namedTy("void");
    const err_void = t.errUnionTy(voidt);

    // fn pass_one() -> !void {}  // #[test]
    const pass_one = t.fnDeclPtr("pass_one", &[_]ast.Param{}, err_void, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{"test"});
    // fn panic_ok() -> !void { return error.boom; }  // #[test] #[should_panic]
    const panic_ok = t.fnDeclPtr("panic_ok", &[_]ast.Param{}, err_void, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.boom"))}, null), &[_][]const u8{ "test", "should_panic" });
    // fn panic_bad() -> void {}  // #[test] #[should_panic] (not fallible)
    const panic_bad = t.fnDeclPtr("panic_bad", &[_]ast.Param{}, voidt, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{ "test", "should_panic" });
    // #test #ignore
    const ignored = t.fnDeclPtr("ignored_test", &[_]ast.Param{}, voidt, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{ "test", "ignore" });
    // #[bench] only
    const bench_fn = t.fnDeclPtr("bench_fn", &[_]ast.Param{}, voidt, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{"bench"});
    // #[test] #[bench] -> test priority
    const dual = t.fnDeclPtr("dual_fn", &[_]ast.Param{}, voidt, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{ "test", "bench" });
    // #[test] returning an error -> FAIL
    const fail_test = t.fnDeclPtr("fail_test", &[_]ast.Param{}, err_void, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.boom"))}, null), &[_][]const u8{"test"});
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = pass_one },
        .{ .fn_decl = panic_ok },
        .{ .fn_decl = panic_bad },
        .{ .fn_decl = ignored },
        .{ .fn_decl = bench_fn },
        .{ .fn_decl = dual },
        .{ .fn_decl = fail_test },
    });

    const c_test = try t.emitTestProgram(f, null, false, 1000);
    // RFC-0014: test-mode main also captures argv.
    try testing.expect(std.mem.indexOf(u8, c_test, "int main(int argc, char **argv)") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "zrt_set_args(argc, argv);") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "int z_passed = 0;") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "expected error") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "should_panic requires a fallible return type") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "skip %s") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "test: %d passed, %d failed, %d skipped") != null);
    try testing.expect(std.mem.indexOf(u8, c_test, "zrt_now_ns") == null);
    try testing.expect(std.mem.indexOf(u8, c_test, "  (void)z_bench_fn();") == null);
    try testing.expect(std.mem.indexOf(u8, c_test, "  z_dual_fn();") != null);

    const c_bench = try t.emitTestProgram(f, null, true, 7);
    try testing.expect(std.mem.indexOf(u8, c_bench, "z_w < 100") != null);
    try testing.expect(std.mem.indexOf(u8, c_bench, "z_i < 7u") != null);
    try testing.expect(std.mem.indexOf(u8, c_bench, "zrt_now_ns()") != null);
    try testing.expect(std.mem.indexOf(u8, c_bench, "bench %s %.3f ns/op") != null);
    try testing.expect(std.mem.indexOf(u8, c_bench, "bench: %d benches, %d failed") != null);
    try testing.expect(std.mem.indexOf(u8, c_bench, "z_panic_ok();") == null);

    const c_filter = try t.emitTestProgram(f, "panic", false, 1000);
    try testing.expect(std.mem.indexOf(u8, c_filter, "z_panic_ok()") != null);
    try testing.expect(std.mem.indexOf(u8, c_filter, "\"panic_bad\"") != null);
    try testing.expect(std.mem.indexOf(u8, c_filter, "z_pass_one();") == null);
    try testing.expect(std.mem.indexOf(u8, c_filter, "z_bench_fn();") == null);

    const pass_file = t.file(&[_]ast.Item{
        .{ .fn_decl = pass_one },
        .{ .fn_decl = panic_ok },
        .{ .fn_decl = ignored },
        .{ .fn_decl = bench_fn },
        .{ .fn_decl = dual },
    });
    const c_pass = try t.emitTestProgram(pass_file, null, false, 1000);
    try t.compileRunExpect(c_pass, "ok   pass_one\nok   panic_ok (expected error)\nskip ignored_test\nskip bench_fn\nok   dual_fn\ntest: 3 passed, 0 failed, 2 skipped\n", 0);

    const fail_file = t.file(&[_]ast.Item{
        .{ .fn_decl = pass_one },
        .{ .fn_decl = panic_bad },
        .{ .fn_decl = fail_test },
    });
    const c_fail = try t.emitTestProgram(fail_file, null, false, 1000);
    try t.compileRunExpect(c_fail, "ok   pass_one\nFAIL panic_bad (should_panic requires a fallible return type)\nFAIL fail_test (error boom)\ntest: 1 passed, 2 failed, 0 skipped\n", 1);
}

test "codegen: RFC-0014 main captures argv via zrt_set_args (ordinary + test mode)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    {
        const hdr = std.fs.cwd().readFileAlloc(t.alloc, "runtime/zrt.h", 4 * 1024 * 1024) catch return error.SkipZigTest;
        if (std.mem.indexOf(u8, hdr, "zrt_set_args") == null) return error.SkipZigTest;
    }
    const argc_fn = t.fnDeclPtr("zrt_argc", &[_]ast.Param{}, t.namedTy("usize"), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    argc_fn.is_extern = true;
    argc_fn.body = null;
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("zrt_argc"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null), &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .fn_decl = argc_fn },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgram(f);
    try testing.expect(std.mem.indexOf(u8, c, "void zrt_set_args(int argc, char **argv);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "int main(int argc, char **argv)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "  zrt_set_args(argc, argv);") != null);
    // argv[0] is the program path; three explicit args -> argc == 4.
    try t.compileRunWithArgs(c, "4\n", &[_][]const u8{ "alpha", "beta", "gamma" });
}

test "codegen: E!T error returns zero-initialize aggregate payloads (.val = {0}) without C warnings" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const str_err = t.errUnionTy(t.namedTy("str"));
    const opt_err = t.errUnionTy(t.optionalTy(i32t));
    const arr_err = t.errUnionTy(t.arrayTy(4, i32t));
    const p_err = t.errUnionTy(t.namedTy("P"));
    const point = t.structDecl("P", &[_]ast.FieldDecl{
        .{ .name = "x", .ty = i32t, .span = .{} },
        .{ .name = "y", .ty = i32t, .span = .{} },
    }, &[_]*ast.FnDecl{});
    const f_str = t.fnDeclPtr("f_str", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, str_err, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.e_bad"))}, null), &[_][]const u8{});
    const f_opt = t.fnDeclPtr("f_opt", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, opt_err, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.e_bad"))}, null), &[_][]const u8{});
    const f_arr = t.fnDeclPtr("f_arr", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, arr_err, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.e_bad"))}, null), &[_][]const u8{});
    const f_p = t.fnDeclPtr("f_p", &[_]ast.Param{.{ .name = "x", .ty = i32t, .span = .{} }}, p_err, t.block(&[_]*ast.Stmt{t.retStmt(t.ident("error.e_bad"))}, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = f_str },
        .{ .fn_decl = f_opt },
        .{ .fn_decl = f_arr },
        .{ .fn_decl = f_p },
        .{ .struct_decl = point },
        .{ .fn_decl = main },
    }));
    try testing.expect(std.mem.indexOf(u8, c, "ze_str z_rv") != null);
    try testing.expect(std.mem.indexOf(u8, c, ".val = 0 };") == null);
    try testing.expect(std.mem.count(u8, c, " = {0};") >= 4);
    try t.compileRunFiles(c, "", &[_][]const u8{"void probe(void) {}"});
}

fn testRegion(c: []const u8, marker: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, c, marker) orelse return null;
    const rest = c[start..];
    const end = std.mem.indexOf(u8, rest, "\n}\n") orelse return null;
    return rest[0 .. end + 2];
}

test "codegen: §8.4 guard-aware BCE — then-branch facts, negatives, invalidation" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    const sl = t.sliceTy(i32t);
    const xs = t.ident("xs");
    const i_var = t.ident("i");
    const len_xs = t.builtin("@len", &[_]*ast.Expr{t.ident("xs")});
    const probe = t.fnDeclPtr("probe", &[_]ast.Param{}, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    probe.is_extern = true;
    probe.body = null;

    // fn guarded(xs: []i32, i: usize) -> i32 { if (i < @len(xs)) { return xs[i]; } return -1; }
    const guarded = t.fnDeclPtr("guarded", &[_]ast.Param{
        .{ .name = "xs", .ty = sl, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, len_xs),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.e(.{ .unary = .{ .op = .neg, .operand = t.intLit("1"), .span = .{} } })),
    }, null), &[_][]const u8{});

    // fn outside(xs: []i32, i: usize) -> i32 { return xs[i]; }
    const outside = t.fnDeclPtr("outside", &[_]ast.Param{
        .{ .name = "xs", .ty = sl, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null), &[_][]const u8{});

    // fn else_side: else branch must keep the check.
    const else_side = t.fnDeclPtr("else_side", &[_]ast.Param{
        .{ .name = "xs", .ty = sl, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, len_xs),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.intLit("0"))}, null),
            }},
            .else_block = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null),
            .span = .{},
        }) })),
        t.retStmt(t.e(.{ .unary = .{ .op = .neg, .operand = t.intLit("1"), .span = .{} } })),
    }, null), &[_][]const u8{});

    // fn le_side: `i <= len` does not prove i < len -> keep check.
    const le_side = t.fnDeclPtr("le_side", &[_]ast.Param{
        .{ .name = "xs", .ty = sl, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.le, i_var, len_xs),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.e(.{ .unary = .{ .op = .neg, .operand = t.intLit("1"), .span = .{} } })),
    }, null), &[_][]const u8{});

    // fn offset_after_guard: `xs[i+1]` is NOT covered by `i < len`.
    const offset_after_guard = t.fnDeclPtr("offset_after_guard", &[_]ast.Param{
        .{ .name = "xs", .ty = sl, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, len_xs),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, t.binary(.add, i_var, t.intLit("1"))))}, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.e(.{ .unary = .{ .op = .neg, .operand = t.intLit("1"), .span = .{} } })),
    }, null), &[_][]const u8{});

    // fn after_call: an unknown call may mutate xs -> fact invalidated.
    const after_call = t.fnDeclPtr("after_call", &[_]ast.Param{
        .{ .name = "xs", .ty = sl, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, len_xs),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{
                    t.exprStmt(t.call(t.ident("probe"), &[_]*ast.Expr{})),
                    t.retStmt(t.index(xs, i_var)),
                }, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.e(.{ .unary = .{ .op = .neg, .operand = t.intLit("1"), .span = .{} } })),
    }, null), &[_][]const u8{});

    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = probe },
        .{ .fn_decl = guarded },
        .{ .fn_decl = outside },
        .{ .fn_decl = else_side },
        .{ .fn_decl = le_side },
        .{ .fn_decl = offset_after_guard },
        .{ .fn_decl = after_call },
        .{ .fn_decl = main },
    }));
    const guarded_r = testRegion(c, "int32_t z_guarded(zs_int32_t xs, size_t i) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, guarded_r, "zrt_check_index") == null);
    try testing.expect(std.mem.indexOf(u8, guarded_r, "(xs).ptr[i]") != null);
    for ([_][]const u8{
        "int32_t z_outside(zs_int32_t xs, size_t i) {",
        "int32_t z_else_side(zs_int32_t xs, size_t i) {",
        "int32_t z_le_side(zs_int32_t xs, size_t i) {",
        "int32_t z_offset_after_guard(zs_int32_t xs, size_t i) {",
        "int32_t z_after_call(zs_int32_t xs, size_t i) {",
    }) |marker| {
        const r = testRegion(c, marker) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, r, "zrt_check_index") != null);
    }
    // Generated C must still compile cleanly (-Werror).
    try t.compileRunFiles(c, "", &[_][]const u8{"void probe(void) {}"});
}

test "codegen: §8.4 LICM-lite — invariant @len hoisted out of loops (and not when mutated/called)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    const sl = t.sliceTy(i32t);
    const xs = t.ident("xs");
    const i_var = t.ident("i");
    const len_xs = t.builtin("@len", &[_]*ast.Expr{t.ident("xs")});
    const probe = t.fnDeclPtr("probe", &[_]ast.Param{}, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    probe.is_extern = true;
    probe.body = null;

    // fn sum(xs: []i32) -> i32 { var i=0; var s=0; while (i<@len(xs)) { s += xs[i]; i += 1; } return s; }
    const sum = t.fnDeclPtr("sum", &[_]ast.Param{.{ .name = "xs", .ty = sl, .span = .{} }}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.letStmt("s", i32t, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, i_var, len_xs), t.block(&[_]*ast.Stmt{
            t.assignStmt(t.ident("s"), .add, t.index(xs, i_var)),
            t.assignStmt(i_var, .add, t.intLit("1")),
        }, null)),
        t.retStmt(t.ident("s")),
    }, null), &[_][]const u8{});
    // fn mutable_loop(mut xs: []i32): element write in body -> do not hoist.
    const mut_loop = t.fnDeclPtr("mut_loop", &[_]ast.Param{.{ .name = "xs", .ty = sl, .span = .{} }}, null, t.block(&[_]*ast.Stmt{
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, i_var, len_xs), t.block(&[_]*ast.Stmt{
            t.assignStmt(t.index(xs, i_var), .assign, t.intLit("0")),
            t.assignStmt(i_var, .add, t.intLit("1")),
        }, null)),
    }, null), &[_][]const u8{});
    // fn called_loop: unknown call in body -> do not hoist.
    const called_loop = t.fnDeclPtr("called_loop", &[_]ast.Param{.{ .name = "xs", .ty = sl, .span = .{} }}, null, t.block(&[_]*ast.Stmt{
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, i_var, len_xs), t.block(&[_]*ast.Stmt{
            t.exprStmt(t.call(t.ident("probe"), &[_]*ast.Expr{})),
            t.assignStmt(i_var, .add, t.intLit("1")),
        }, null)),
    }, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = probe },
        .{ .fn_decl = sum },
        .{ .fn_decl = mut_loop },
        .{ .fn_decl = called_loop },
        .{ .fn_decl = main },
    }));
    const sum_r = testRegion(c, "int32_t z_sum(zs_int32_t xs) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, sum_r, "size_t z_len_") != null);
    try testing.expect(std.mem.indexOf(u8, sum_r, "while ((i) < (z_len_") != null);
    // Mutating/calling loops keep length reads in the condition (no hoist).
    for ([_][]const u8{ "void z_mut_loop(zs_int32_t xs) {", "void z_called_loop(zs_int32_t xs) {" }) |marker| {
        const r = testRegion(c, marker) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, r, "size_t z_len_") == null);
        try testing.expect(std.mem.indexOf(u8, r, "while ((i) < (((size_t)(xs).len)))") != null);
    }
    try t.compileRunFiles(c, "", &[_][]const u8{"void probe(void) {}"});
}

test "codegen: §8.4 M2-16 checked-arithmetic elimination — in-range loops vs unknown ranges" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    const probe = t.fnDeclPtr("probe_i32", &[_]ast.Param{}, i32t, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    probe.is_extern = true;
    probe.body = null;
    // fn sum4() -> i32 { let xs = [4]i32{1,2,3,4}; var sum: i32 = 0; var i: usize = 0;
    //                     while (i < 4) { sum += xs[i]; i += 1; } return sum; }
    const arr = t.arrayLitExpr(i32t, &[_]*ast.Expr{ t.intLit("1"), t.intLit("2"), t.intLit("3"), t.intLit("4") });
    const inner = t.block(&[_]*ast.Stmt{
        t.assignStmt(t.ident("sum"), .add, t.index(t.ident("xs"), t.ident("i"))),
        t.assignStmt(t.ident("i"), .add, t.intLit("1")),
    }, null);
    const sum4 = t.fnDeclPtr("sum4", &[_]ast.Param{}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("xs", t.arrayTy(4, i32t), arr, false),
        t.letStmt("sum", i32t, t.intLit("0"), true),
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, t.ident("i"), t.intLit("4")), inner),
        t.retStmt(t.ident("sum")),
    }, null), &[_][]const u8{});
    // Negative: unknown loop bound + unknown value range -> checked adds must stay.
    // fn unknown(n: usize) -> i32 { var acc: i32 = 0; var i: usize = 0;
    //     while (i < n) { acc += probe_i32(); i += 1; } return acc; }
    const unk_inner = t.block(&[_]*ast.Stmt{
        t.assignStmt(t.ident("acc"), .add, t.call(t.ident("probe_i32"), &[_]*ast.Expr{})),
        t.assignStmt(t.ident("i"), .add, t.intLit("1")),
    }, null);
    const unknown = t.fnDeclPtr("unknown", &[_]ast.Param{.{ .name = "n", .ty = uszt, .span = .{} }}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("acc", i32t, t.intLit("0"), true),
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, t.ident("i"), t.ident("n")), unk_inner),
        t.retStmt(t.ident("acc")),
    }, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = probe },
        .{ .fn_decl = sum4 },
        .{ .fn_decl = unknown },
        .{ .fn_decl = main },
    }));
    const sum_r = testRegion(c, "int32_t z_sum4(void) {") orelse return error.TestUnexpectedResult;
    std.debug.print("SUMR2:\n{s}\n", .{sum_r});
    // In-range accumulator and induction counter: plain C arithmetic.
    try testing.expect(std.mem.indexOf(u8, sum_r, "sum += ") != null);
    try testing.expect(std.mem.indexOf(u8, sum_r, "zrt_add_i32") == null);
    try testing.expect(std.mem.indexOf(u8, sum_r, "zrt_add_u64") == null);
    const unk_r = testRegion(c, "int32_t z_unknown(size_t n) {") orelse return error.TestUnexpectedResult;
    // Unknown bound/unknown value range: keep checked arithmetic (no semantic loss).
    try testing.expect(std.mem.indexOf(u8, unk_r, "zrt_add_i32") != null);
    try t.compileRunFiles(c, "", &[_][]const u8{"int probe_i32(void) { return 1; }"});
}

test "codegen: §8.4 M2-17 constant-bound guard facts + p*p induction" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    const a4 = t.arrayTy(4, i32t);
    const a2 = t.arrayTy(2, i32t);
    const xs = t.ident("xs");
    const i_var = t.ident("i");
    const mkLit = struct {
        fn arr(tb: *TestBuilder, n: u64) *ast.Expr {
            var elems: [8]*ast.Expr = undefined;
            var k: usize = 0;
            while (k < n) : (k += 1) elems[k] = tb.intLit("1");
            return tb.arrayLitExpr(i32tRef(tb), elems[0..@intCast(n)]);
        }
        fn i32tRef(tb: *TestBuilder) *ast.TypeRef {
            return tb.namedTy("i32");
        }
    };
    _ = mkLit;
    // Inline array literal helper via function calls.
    // fn g4(xs: [4]i32, i: usize) -> i32 { if (i < 4) { return xs[i]; } return 0; }
    const g4 = t.fnDeclPtr("g4", &[_]ast.Param{
        .{ .name = "xs", .ty = a4, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, t.intLit("4")),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.intLit("0")),
    }, null), &[_][]const u8{});
    // Negative: condition bound 8 != array length 4 -> keep the check.
    const bad8 = t.fnDeclPtr("bad8", &[_]ast.Param{
        .{ .name = "xs", .ty = a4, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, t.intLit("8")),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.intLit("0")),
    }, null), &[_][]const u8{});
    // Negative: array length 2 but condition i < 4 -> keep the check.
    const bad2 = t.fnDeclPtr("bad2", &[_]ast.Param{
        .{ .name = "xs", .ty = a2, .span = .{} },
        .{ .name = "i", .ty = uszt, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.e(.{ .if_expr = @constCast(&ast.IfExpr{
            .branches = &[_]ast.IfExpr.Branch{.{
                .cond = t.binary(.lt, i_var, t.intLit("4")),
                .capture = null,
                .then = t.block(&[_]*ast.Stmt{t.retStmt(t.index(xs, i_var))}, null),
            }},
            .else_block = null,
            .span = .{},
        }) })),
        t.retStmt(t.intLit("0")),
    }, null), &[_][]const u8{});
    // p*p induction: fn sq() -> usize { var p: usize = 2; while (p * p < 512) { p += 1; } return p; }
    const sq = t.fnDeclPtr("sq", &[_]ast.Param{}, uszt, t.block(&[_]*ast.Stmt{
        t.letStmt("p", uszt, t.intLit("2"), true),
        t.whileStmt(t.binary(.lt, t.binary(.mul, t.ident("p"), t.ident("p")), t.intLit("512")), t.block(&[_]*ast.Stmt{t.assignStmt(t.ident("p"), .add, t.intLit("1"))}, null)),
        t.retStmt(t.ident("p")),
    }, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = g4 },
        .{ .fn_decl = bad8 },
        .{ .fn_decl = bad2 },
        .{ .fn_decl = sq },
        .{ .fn_decl = main },
    }));
    const g4r = testRegion(c, "int32_t z_g4(za4_int32_t xs, size_t i) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, g4r, "zrt_check_index") == null);
    const b8r = testRegion(c, "int32_t z_bad8(za4_int32_t xs, size_t i) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, b8r, "zrt_check_index") != null);
    const b2r = testRegion(c, "int32_t z_bad2(za2_int32_t xs, size_t i) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, b2r, "zrt_check_index") != null);
    const sqr = testRegion(c, "size_t z_sq(void) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, sqr, "zrt_mul_u64") == null);
    try testing.expect(std.mem.indexOf(u8, sqr, "zrt_add_u64") == null);
    try t.compileRun(c, "");
}

test "codegen: RFC-0015 comptime value params — Buf<i32,4>/Buf<i32,8> instances (array fields/@sizeOf)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const usize_id = try ctx.add(.{ .int = .{ .bits = 64, .signed = false } });
    const arr4_id = try ctx.add(.{ .array = .{ .len = 4, .elem = i32_id } });
    const arr8_id = try ctx.add(.{ .array = .{ .len = 8, .elem = i32_id } });
    const buf4_id = try ctx.add(.{ .named = "Buf$i32$4" });
    const buf8_id = try ctx.add(.{ .named = "Buf$i32$8" });
    var prog = types.Program.init(t.alloc, &ctx);

    // Cloned instance declarations (checker output): [N]T already substituted.
    const buf4_decl = t.structDecl("Buf", &[_]ast.FieldDecl{
        .{ .name = "data", .ty = t.arrayTy(4, i32t), .span = .{} },
        .{ .name = "len", .ty = uszt, .span = .{} },
    }, &[_]*ast.FnDecl{});
    buf4_decl.generics = &[_]ast.GenericParam{};
    const buf8_decl = t.structDecl("Buf", &[_]ast.FieldDecl{
        .{ .name = "data", .ty = t.arrayTy(8, i32t), .span = .{} },
        .{ .name = "len", .ty = uszt, .span = .{} },
    }, &[_]*ast.FnDecl{});
    buf8_decl.generics = &[_]ast.GenericParam{};

    try prog.aggregates.put("Buf$i32$4", try t.aggInfo("Buf$i32$4", &[_]types.FieldInfo{
        .{ .name = "data", .ty = arr4_id, .public = true },
        .{ .name = "len", .ty = usize_id, .public = true },
    }, &[_]TestMethod{}));
    try prog.aggregates.put("Buf$i32$8", try t.aggInfo("Buf$i32$8", &[_]types.FieldInfo{
        .{ .name = "data", .ty = arr8_id, .public = true },
        .{ .name = "len", .ty = usize_id, .public = true },
    }, &[_]TestMethod{}));
    try prog.instantiations.append(.{
        .base_name = "Buf",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{ "i32", "4" },
        .mangled = "Buf$i32$4",
        .struct_decl = buf4_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Buf",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{ "i32", "8" },
        .mangled = "Buf$i32$8",
        .struct_decl = buf8_decl,
    });
    _ = buf4_id;
    _ = buf8_id;

    const ta4 = &[_]*ast.TypeRef{ t.namedTy("i32"), t.intLitRef(4) };
    const ta8 = &[_]*ast.TypeRef{ t.namedTy("i32"), t.intLitRef(8) };
    const arr4 = t.arrayLitExpr(i32t, &[_]*ast.Expr{ t.intLit("1"), t.intLit("2"), t.intLit("3"), t.intLit("4") });
    const arr8 = t.arrayLitExpr(i32t, &[_]*ast.Expr{ t.intLit("1"), t.intLit("2"), t.intLit("3"), t.intLit("4"), t.intLit("5"), t.intLit("6"), t.intLit("7"), t.intLit("8") });
    const a_ident = t.ident("a");
    const b_ident = t.ident("b");
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("a", t.namedTyArgs("Buf", ta4), t.structInitExplicit("Buf", ta4, &[_]ast.FieldInit{
            .{ .name = "data", .value = arr4, .span = .{} },
            .{ .name = "len", .value = t.cast(t.intLit("4"), uszt), .span = .{} },
        }), false),
        t.letStmt("b", t.namedTyArgs("Buf", ta8), t.structInitExplicit("Buf", ta8, &[_]ast.FieldInit{
            .{ .name = "data", .value = arr8, .span = .{} },
            .{ .name = "len", .value = t.cast(t.intLit("8"), uszt), .span = .{} },
        }), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.index(t.field(a_ident, "data"), t.intLit("0")), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.index(t.field(b_ident, "data"), t.intLit("7")), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.binary(.add, t.field(a_ident, "len"), t.field(b_ident, "len")), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.builtinTypeArg("@sizeOf", t.namedTyArgs("Buf", ta4), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.builtinTypeArg("@sizeOf", t.namedTyArgs("Buf", ta8), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{.{ .fn_decl = main }});
    const c = try t.emitProgramWithProgram(f, &prog);
    // Two distinct C instances; sanitize turns `$` into `_`.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "struct z_g_Buf_i32_4 {"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c, "struct z_g_Buf_i32_8 {"));
    try testing.expect(std.mem.indexOf(u8, c, "struct z_g_Buf_i32 {") == null);
    // Array fields are concrete [4]/[8] arrays in each instance.
    try testing.expect(std.mem.indexOf(u8, c, "typedef struct { int32_t d[4]; } za4_int32_t;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "typedef struct { int32_t d[8]; } za8_int32_t;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "za4_int32_t data;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "za8_int32_t data;") != null);
    // Value args are part of @sizeOf resolution: 16+8=24, 32+8=40.
    try t.compileRun(c, "1\n8\n12\n24\n40\n");
}

test "codegen: RFC-0015 unresolved int_lit/array_param TypeRefs are defensive E0901" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    // Param typed as an unresolved `[N]T` array param (checker must resolve it).
    const bad_param = t.fnDeclPtr("bad_param", &[_]ast.Param{
        .{ .name = "x", .ty = t.arrayParamRef("N", i32t), .span = .{} },
    }, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    // Param typed as a comptime integer value (never a valid runtime type).
    const bad_val = t.fnDeclPtr("bad_val", &[_]ast.Param{
        .{ .name = "x", .ty = t.intLitRef(4), .span = .{} },
    }, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});

    const mk = struct {
        fn go(tb: *TestBuilder, decl: *ast.FnDecl) !void {
            const f = tb.file(&[_]ast.Item{ .{ .fn_decl = decl }, .{ .fn_decl = tb.fnDeclPtr("main_unused", &[_]ast.Param{}, null, tb.block(&[_]*ast.Stmt{}, null), &[_][]const u8{}) } });
            var out = std.ArrayList(u8).init(tb.alloc);
            var diags = diag.DiagBag.init(tb.alloc);
            const res = emit(tb.alloc, .{
                .modules = &[_]ModuleInput{.{ .name = "main", .path = "test.z", .file = f }},
                .diags = &diags,
            }, out.writer());
            try testing.expect(res == error.CodegenFailed);
            var found = false;
            for (diags.items.items) |d| {
                if (std.mem.eql(u8, d.code, "E0901") and std.mem.indexOf(u8, d.message, "comptime") != null) found = true;
            }
            try testing.expect(found);
        }
    };
    _ = main;
    try mk.go(&t, bad_param);
    try mk.go(&t, bad_val);
}

test "codegen: M2-19b &T aggregate field/index access uses -> (generic + plain struct)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const usize_id = try ctx.add(.{ .int = .{ .bits = 64, .signed = false } });
    const arr4_id = try ctx.add(.{ .array = .{ .len = 4, .elem = i32_id } });
    var prog = types.Program.init(t.alloc, &ctx);
    const buf_decl = t.structDecl("Buf", &[_]ast.FieldDecl{
        .{ .name = "data", .ty = t.arrayTy(4, i32t), .span = .{} },
        .{ .name = "len", .ty = uszt, .span = .{} },
    }, &[_]*ast.FnDecl{});
    buf_decl.generics = &[_]ast.GenericParam{};
    try prog.aggregates.put("Buf$i32$4", try t.aggInfo("Buf$i32$4", &[_]types.FieldInfo{
        .{ .name = "data", .ty = arr4_id, .public = true },
        .{ .name = "len", .ty = usize_id, .public = true },
    }, &[_]TestMethod{}));
    try prog.instantiations.append(.{
        .base_name = "Buf",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{ "i32", "4" },
        .mangled = "Buf$i32$4",
        .struct_decl = buf_decl,
    });
    const ta4 = &[_]*ast.TypeRef{ t.namedTy("i32"), t.intLitRef(4) };
    const buf_ty = t.namedTyArgs("Buf", ta4);
    const b_ident = t.ident("b");
    const i_ident = t.ident("i");
    const s_ident = t.ident("s");
    // fn total(b: &Buf<i32,4>) -> i32 { var s=0; var i=0; while (i < b.len) { s += b.data[i]; i += 1; } return s; }
    const total = t.fnDeclPtr("total", &[_]ast.Param{
        .{ .name = "b", .ty = t.ptrTy(buf_ty, false), .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("s", i32t, t.intLit("0"), true),
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, i_ident, t.field(b_ident, "len")), t.block(&[_]*ast.Stmt{
            t.assignStmt(s_ident, .add, t.index(t.field(b_ident, "data"), i_ident)),
            t.assignStmt(i_ident, .add, t.intLit("1")),
        }, null)),
        t.retStmt(s_ident),
    }, null), &[_][]const u8{});

    // Plain-struct regression: fn getx(p: &Point) -> i32 { return p.x; }
    const point = t.structDecl("Point", &[_]ast.FieldDecl{
        .{ .name = "x", .ty = i32t, .span = .{} },
    }, &[_]*ast.FnDecl{});
    const p_ident = t.ident("p");
    const getx = t.fnDeclPtr("getx", &[_]ast.Param{
        .{ .name = "p", .ty = t.ptrTy(t.namedTy("Point"), false), .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.field(p_ident, "x"))}, null), &[_][]const u8{});

    const arr4 = t.arrayLitExpr(i32t, &[_]*ast.Expr{ t.intLit("1"), t.intLit("2"), t.intLit("3"), t.intLit("4") });
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("b", buf_ty, t.structInitExplicit("Buf", ta4, &[_]ast.FieldInit{
            .{ .name = "data", .value = arr4, .span = .{} },
            .{ .name = "len", .value = t.cast(t.intLit("4"), uszt), .span = .{} },
        }), false),
        t.letStmt("p", t.namedTy("Point"), t.structInit("Point", &[_]ast.FieldInit{
            .{ .name = "x", .value = t.intLit("7"), .span = .{} },
        }), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(
            t.call(t.ident("total"), &[_]*ast.Expr{t.e(.{ .unary = .{ .op = .addr_of, .operand = b_ident, .span = .{} } })}),
            t.namedTy("i64"),
        )})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(
            t.call(t.ident("getx"), &[_]*ast.Expr{t.e(.{ .unary = .{ .op = .addr_of, .operand = t.ident("p"), .span = .{} } })}),
            t.namedTy("i64"),
        )})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .struct_decl = point },
        .{ .fn_decl = getx },
        .{ .fn_decl = total },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgramWithProgram(f, &prog);
    const tr = testRegion(c, "int32_t z_total(z_g_Buf_i32_4* b) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, tr, "(b)->len") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "(b)->data") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "(b).len") == null);
    try testing.expect(std.mem.indexOf(u8, tr, "(b).data") == null);
    const gr = testRegion(c, "int32_t z_getx(z_Point* p) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, gr, "(p)->x") != null);
    try testing.expect(std.mem.indexOf(u8, gr, "(p).x") == null);
    // -Werror compile + run: total = 1+2+3+4 = 10, getx = 7.
    try t.compileRun(c, "10\n7\n");
}

test "codegen: M2-20 range-index elimination + trip-count unchecked add (positive/negative)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const i64t = t.namedTy("i64");
    const uszt = t.namedTy("usize");

    // fn counted() -> i64 { var total=0; var i=0; while(i<4){ var j=0; while(j<8){ total += 1; j += 1; } i += 1; } return total; }
    const counted = t.fnDeclPtr("counted", &[_]ast.Param{}, i64t, t.block(&[_]*ast.Stmt{
        t.letStmt("total", i64t, t.intLit("0"), true),
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, t.ident("i"), t.intLit("4")), t.block(&[_]*ast.Stmt{
            t.letStmt("j", uszt, t.intLit("0"), true),
            t.whileStmt(t.binary(.lt, t.ident("j"), t.intLit("8")), t.block(&[_]*ast.Stmt{
                t.assignStmt(t.ident("total"), .add, t.intLit("1")),
                t.assignStmt(t.ident("j"), .add, t.intLit("1")),
            }, null)),
            t.assignStmt(t.ident("i"), .add, t.intLit("1")),
        }, null)),
        t.retStmt(t.ident("total")),
    }, null), &[_][]const u8{});

    // Negative: unknown trip count (parameter n) -> checked i64 add stays.
    const unknown = t.fnDeclPtr("unknown_n", &[_]ast.Param{.{ .name = "n", .ty = uszt, .span = .{} }}, i64t, t.block(&[_]*ast.Stmt{
        t.letStmt("acc", i64t, t.intLit("0"), true),
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, t.ident("i"), t.ident("n")), t.block(&[_]*ast.Stmt{
            t.assignStmt(t.ident("acc"), .add, t.intLit("1")),
            t.assignStmt(t.ident("i"), .add, t.intLit("1")),
        }, null)),
        t.retStmt(t.ident("acc")),
    }, null), &[_][]const u8{});

    // fn pidx() -> i32 { let a=[16]i32{1..16}; var p=0; var s=0; while (p*p < 16) { s += a[p]; p += 1; } return s; }
    const arr16 = t.arrayLitExpr(i32t, &[_]*ast.Expr{
        t.intLit("1"),  t.intLit("2"),  t.intLit("3"),  t.intLit("4"),
        t.intLit("5"),  t.intLit("6"),  t.intLit("7"),  t.intLit("8"),
        t.intLit("9"),  t.intLit("10"), t.intLit("11"), t.intLit("12"),
        t.intLit("13"), t.intLit("14"), t.intLit("15"), t.intLit("16"),
    });
    const p_sq_cond = t.binary(.lt, t.binary(.mul, t.ident("p"), t.ident("p")), t.intLit("16"));
    const pidx = t.fnDeclPtr("pidx", &[_]ast.Param{}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("a", t.arrayTy(16, i32t), arr16, false),
        t.letStmt("p", uszt, t.intLit("0"), true),
        t.letStmt("s", i32t, t.intLit("0"), true),
        t.whileStmt(p_sq_cond, t.block(&[_]*ast.Stmt{
            t.assignStmt(t.ident("s"), .add, t.index(t.ident("a"), t.ident("p"))),
            t.assignStmt(t.ident("p"), .add, t.intLit("1")),
        }, null)),
        t.retStmt(t.ident("s")),
    }, null), &[_][]const u8{});
    // Negative: [2]T but proven range p<=3 -> must keep the bounds check.
    const arr2 = t.arrayLitExpr(i32t, &[_]*ast.Expr{ t.intLit("1"), t.intLit("2") });
    const bad = t.fnDeclPtr("bad_range", &[_]ast.Param{}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("a", t.arrayTy(2, i32t), arr2, false),
        t.letStmt("p", uszt, t.intLit("0"), true),
        t.letStmt("s", i32t, t.intLit("0"), true),
        t.whileStmt(p_sq_cond, t.block(&[_]*ast.Stmt{
            t.assignStmt(t.ident("s"), .add, t.index(t.ident("a"), t.ident("p"))),
            t.assignStmt(t.ident("p"), .add, t.intLit("1")),
        }, null)),
        t.retStmt(t.ident("s")),
    }, null), &[_][]const u8{});

    const main_body = t.block(&[_]*ast.Stmt{
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("counted"), &[_]*ast.Expr{}), i64t)})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("pidx"), &[_]*ast.Expr{}), i64t)})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = counted },
        .{ .fn_decl = unknown },
        .{ .fn_decl = pidx },
        .{ .fn_decl = bad },
        .{ .fn_decl = main },
    }));
    const cr = testRegion(c, "int64_t z_counted(void) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, cr, "zrt_add_i64") == null);
    try testing.expect(std.mem.indexOf(u8, cr, "total += ") != null);
    const ur = testRegion(c, "int64_t z_unknown_n(size_t n) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, ur, "zrt_add_i64") != null);
    const pr = testRegion(c, "int32_t z_pidx(void) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, pr, "zrt_check_index") == null);
    try testing.expect(std.mem.indexOf(u8, pr, "zrt_mul_u64") == null);
    const br = testRegion(c, "int32_t z_bad_range(void) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, br, "zrt_check_index") != null);
    // counted = 4*8 = 32; pidx = 1+2+3+4 = 10.
    try t.compileRun(c, "32\n10\n");
}

test "codegen: RFC-0019 generic interface dyn — Container<i32>/Container<str> two instances" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    var ctx = try types.TypeCtx.init(t.alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    const i64_id = try ctx.add(.{ .int = .{ .bits = 64, .signed = true } });
    const str_id = try ctx.add(.str);
    const box_i32_id = try ctx.add(.{ .named = "Box$i32" });
    const box_str_id = try ctx.add(.{ .named = "Box$str" });
    var prog = types.Program.init(t.alloc, &ctx);

    const i32t = t.namedTy("i32");
    const i64t = t.namedTy("i64");
    const strt = t.namedTy("str");
    const box_i32_ty = t.namedTy("Box$i32");
    const box_str_ty = t.namedTy("Box$str");

    // ---- generic Box<T> base declaration (never emitted as base)
    const box_decl = t.structDecl("Box", &[_]ast.FieldDecl{
        .{ .name = "value", .ty = t.namedTy("T"), .span = .{} },
    }, &[_]*ast.FnDecl{});
    box_decl.generics = &[_]ast.GenericParam{.{ .name = "T" }};

    // ---- Box<i32> concrete methods
    const bi_get = t.fnDeclPtr("get", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(box_i32_ty, false), .is_self = true, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.field(t.selfRef(), "value"))}, null), &[_][]const u8{});
    const bi_label = t.fnDeclPtr("label", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(box_i32_ty, false), .is_self = true, .span = .{} },
    }, i64t, t.block(&[_]*ast.Stmt{t.retStmt(t.intLit("11"))}, null), &[_][]const u8{});
    // ---- Box<str> concrete methods
    const bs_get = t.fnDeclPtr("get", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(box_str_ty, false), .is_self = true, .span = .{} },
    }, strt, t.block(&[_]*ast.Stmt{t.retStmt(t.field(t.selfRef(), "value"))}, null), &[_][]const u8{});
    const bs_label = t.fnDeclPtr("label", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(box_str_ty, false), .is_self = true, .span = .{} },
    }, i64t, t.block(&[_]*ast.Stmt{t.retStmt(t.intLit("22"))}, null), &[_][]const u8{});

    // ---- interface instances Container<i32>/Container<str> (checker-mangled)
    const ci_get = t.fnDeclPtr("get", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} },
    }, i32t, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    ci_get.body = null;
    const ci_label = t.fnDeclPtr("label", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} },
    }, i64t, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    ci_label.body = null;
    const cs_get = t.fnDeclPtr("get", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} },
    }, strt, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    cs_get.body = null;
    const cs_label = t.fnDeclPtr("label", &[_]ast.Param{
        .{ .name = "self", .ty = t.ptrTy(t.namedTy("Self"), false), .is_self = true, .span = .{} },
    }, i64t, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    cs_label.body = null;

    // ---- Program aggregate metadata for the two target instances
    try prog.aggregates.put("Box$i32", try t.aggInfo("Box$i32", &[_]types.FieldInfo{
        .{ .name = "value", .ty = i32_id, .public = true },
    }, &[_]TestMethod{
        .{ .name = "get", .decl = bi_get },
        .{ .name = "label", .decl = bi_label },
    }));
    try prog.aggregates.put("Box$str", try t.aggInfo("Box$str", &[_]types.FieldInfo{
        .{ .name = "value", .ty = str_id, .public = true },
    }, &[_]TestMethod{
        .{ .name = "get", .decl = bs_get },
        .{ .name = "label", .decl = bs_label },
    }));
    try prog.fn_sigs.put("Box$i32.get", .{
        .name = "Box$i32.get",
        .params = &[_]types.ParamInfo{.{ .name = "self", .ty = try ctx.add(.{ .ptr = .{ .child = box_i32_id, .mutable = false } }), .mutable = false }},
        .ret = i32_id,
        .decl = bi_get,
    });
    try prog.fn_sigs.put("Box$i32.label", .{
        .name = "Box$i32.label",
        .params = &[_]types.ParamInfo{.{ .name = "self", .ty = try ctx.add(.{ .ptr = .{ .child = box_i32_id, .mutable = false } }), .mutable = false }},
        .ret = i64_id,
        .decl = bi_label,
    });
    try prog.fn_sigs.put("Box$str.get", .{
        .name = "Box$str.get",
        .params = &[_]types.ParamInfo{.{ .name = "self", .ty = try ctx.add(.{ .ptr = .{ .child = box_str_id, .mutable = false } }), .mutable = false }},
        .ret = str_id,
        .decl = bs_get,
    });
    try prog.fn_sigs.put("Box$str.label", .{
        .name = "Box$str.label",
        .params = &[_]types.ParamInfo{.{ .name = "self", .ty = try ctx.add(.{ .ptr = .{ .child = box_str_id, .mutable = false } }), .mutable = false }},
        .ret = i64_id,
        .decl = bs_label,
    });
    try prog.instantiations.append(.{
        .base_name = "Box",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{i32_id},
        .type_names = &[_][]const u8{"i32"},
        .mangled = "Box$i32",
        .struct_decl = box_decl,
    });
    try prog.instantiations.append(.{
        .base_name = "Box",
        .kind = .aggregate,
        .type_args = &[_]types.TypeId{str_id},
        .type_names = &[_][]const u8{"str"},
        .mangled = "Box$str",
        .struct_decl = box_decl,
    });

    // ---- Program interface metadata (mangled instance keys)
    const ci_info = try t.alloc.create(types.InterfaceInfo);
    var ci_methods = std.StringHashMap(*const ast.FnDecl).init(t.alloc);
    try ci_methods.put("get", ci_get);
    try ci_methods.put("label", ci_label);
    ci_info.* = .{ .name = "Container$i32", .methods = ci_methods, .method_names = &[_][]const u8{ "get", "label" } };
    try prog.interfaces.put("Container$i32", ci_info);
    const cs_info = try t.alloc.create(types.InterfaceInfo);
    var cs_methods = std.StringHashMap(*const ast.FnDecl).init(t.alloc);
    try cs_methods.put("get", cs_get);
    try cs_methods.put("label", cs_label);
    cs_info.* = .{ .name = "Container$str", .methods = cs_methods, .method_names = &[_][]const u8{ "get", "label" } };
    try prog.interfaces.put("Container$str", cs_info);
    try prog.impls.append(.{ .interface = "Container$i32", .target = "Box$i32", .methods = &[_]types.ImplMethod{
        .{ .name = "get", .fn_key = "Box$i32.get" },
        .{ .name = "label", .fn_key = "Box$i32.label" },
    } });
    try prog.impls.append(.{ .interface = "Container$str", .target = "Box$str", .methods = &[_]types.ImplMethod{
        .{ .name = "get", .fn_key = "Box$str.get" },
        .{ .name = "label", .fn_key = "Box$str.label" },
    } });
    try prog.dyn_interfaces.put("Container$i32", {});
    try prog.dyn_interfaces.put("Container$str", {});

    // ---- main: two dyn instances through their own vtables
    const bi = t.ident("bi");
    const bs = t.ident("bs");
    const ci = t.ident("ci");
    const cs = t.ident("cs");
    const main_body = t.block(&[_]*ast.Stmt{
        t.letStmt("bi", box_i32_ty, t.structInitExplicit("Box", &[_]*ast.TypeRef{t.namedTy("i32")}, &[_]ast.FieldInit{
            .{ .name = "value", .value = t.intLit("7"), .span = .{} },
        }), true),
        t.letStmt("bs", box_str_ty, t.structInitExplicit("Box", &[_]*ast.TypeRef{t.namedTy("str")}, &[_]ast.FieldInit{
            .{ .name = "value", .value = t.strLit("hi"), .span = .{} },
        }), true),
        t.letStmt("ci", t.namedTy("dyn Container$i32"), t.e(.{ .unary = .{ .op = .addr_of, .operand = bi, .span = .{} } }), false),
        t.letStmt("cs", t.namedTy("dyn Container$str"), t.e(.{ .unary = .{ .op = .addr_of, .operand = bs, .span = .{} } }), false),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.field(ci, "get"), &[_]*ast.Expr{}), i64t)})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.call(t.field(ci, "label"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print", &[_]*ast.Expr{t.call(t.field(cs, "get"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.call(t.field(cs, "label"), &[_]*ast.Expr{})})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_u", &[_]*ast.Expr{t.cast(t.builtin("@sizeOf", &[_]*ast.Expr{t.ident("dyn Container$i32")}), t.namedTy("u64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const f = t.file(&[_]ast.Item{
        .{ .struct_decl = box_decl },
        .{ .fn_decl = main },
    });
    const c = try t.emitProgramWithProgram(f, &prog);
    // Per-instance dyn/vtable typedefs and impl thunks (no collisions).
    try testing.expect(std.mem.indexOf(u8, c, "typedef struct z_dyn_Container_i32 { void* ptr; const z_vt_Container_i32* vt; } z_dyn_Container_i32;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "typedef struct z_dyn_Container_str { void* ptr; const z_vt_Container_str* vt; } z_dyn_Container_str;") != null);
    try testing.expect(std.mem.indexOf(u8, c, "static const z_vt_Container_i32 z_vt_Container_i32_Box_i32 = {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "static const z_vt_Container_str z_vt_Container_str_Box_str = {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "static int32_t z_vt_Container_i32_Box_i32_get(void* self)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "static zstr z_vt_Container_str_Box_str_get(void* self)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Box_i32_get((z_g_Box_i32*)self)") != null);
    try testing.expect(std.mem.indexOf(u8, c, "z_g_Box_str_get((z_g_Box_str*)self)") != null);
    // Unused generic base interface must not emit C.
    try testing.expect(std.mem.indexOf(u8, c, "z_dyn_Container {") == null);
    try t.compileRun(c, "7\n11\nhi\n22\n16\n");
}

test "codegen: M3-2 raw local fixed arrays — direct T name[N] vs escape wrapper" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i32t = t.namedTy("i32");
    const uszt = t.namedTy("usize");
    const a4 = t.arrayTy(4, i32t);
    const lit = t.arrayLitExpr(i32t, &[_]*ast.Expr{ t.intLit("1"), t.intLit("2"), t.intLit("3"), t.intLit("4") });
    const xs = t.ident("xs");
    const i_var = t.ident("i");
    const s_var = t.ident("s");
    // fn sum() -> i32 { let xs=[4]i32{1,2,3,4}; var s=0; var i=0;
    //                   while (i < @len(xs)) { s += xs[i]; i += 1; } return s; }
    const sum = t.fnDeclPtr("sum", &[_]ast.Param{}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("xs", a4, lit, false),
        t.letStmt("s", i32t, t.intLit("0"), true),
        t.letStmt("i", uszt, t.intLit("0"), true),
        t.whileStmt(t.binary(.lt, i_var, t.builtin("@len", &[_]*ast.Expr{xs})), t.block(&[_]*ast.Stmt{
            t.assignStmt(s_var, .add, t.index(xs, i_var)),
            t.assignStmt(i_var, .add, t.intLit("1")),
        }, null)),
        t.retStmt(s_var),
    }, null), &[_][]const u8{});
    // fn consume(a: [4]i32) -> i32 { return a[0]; }
    const a_param = t.ident("a");
    const consume = t.fnDeclPtr("consume", &[_]ast.Param{.{ .name = "a", .ty = a4, .span = .{} }}, i32t, t.block(&[_]*ast.Stmt{t.retStmt(t.index(a_param, t.intLit("0")))}, null), &[_][]const u8{});
    // fn caller() -> i32 { let xs=[4]i32{...}; return consume(xs); }  // 按值传参 → wrapper
    const caller = t.fnDeclPtr("caller", &[_]ast.Param{}, i32t, t.block(&[_]*ast.Stmt{
        t.letStmt("xs", a4, lit, false),
        t.retStmt(t.call(t.ident("consume"), &[_]*ast.Expr{xs})),
    }, null), &[_][]const u8{});
    const main_body = t.block(&[_]*ast.Stmt{
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("sum"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
        t.exprStmt(t.builtin("@print_i", &[_]*ast.Expr{t.cast(t.call(t.ident("caller"), &[_]*ast.Expr{}), t.namedTy("i64"))})),
        t.exprStmt(t.builtin("@println", &[_]*ast.Expr{t.strLit("")})),
    }, null);
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, main_body, &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = sum },
        .{ .fn_decl = consume },
        .{ .fn_decl = caller },
        .{ .fn_decl = main },
    }));
    const sum_r = testRegion(c, "int32_t z_sum(void) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, sum_r, "int32_t xs[4] = {") != null);
    try testing.expect(std.mem.indexOf(u8, sum_r, "za4_int32_t xs") == null);
    try testing.expect(std.mem.indexOf(u8, sum_r, "(xs)[i]") != null);
    const caller_r = testRegion(c, "int32_t z_caller(void) {") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, caller_r, "za4_int32_t xs =") != null);
    try testing.expect(std.mem.indexOf(u8, caller_r, "consume(xs)") != null);
    try t.compileRun(c, "10\n1\n");
}

test "codegen: M3-4 coverage — instrumented counters/table sorted, default off" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const used = t.fnDeclPtr("used", &[_]ast.Param{}, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const never = t.fnDeclPtr("never", &[_]ast.Param{}, null, t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(&[_]*ast.Stmt{
        t.exprStmt(t.call(t.ident("used"), &[_]*ast.Expr{})),
    }, null), &[_][]const u8{});
    const file = t.file(&[_]ast.Item{ .{ .fn_decl = used }, .{ .fn_decl = never }, .{ .fn_decl = main } });
    const c = try t.emitProgramCoverage(file);
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_counts[") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_functions[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "Z_COVERAGE_FILE") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_counts[") != null);
    // M3-6: line counters + stable (file,line) table + @L dump record.
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_lines[") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_lines_table[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "@L\\t%s\\t%d\\t%u") != null);
    // M3-7: branch truth/total counters + @B/@N dump records.
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_br_true[") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_br_total[") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "@B\\t%s\\t%d\\t%u") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "@N\\t%s\\t%d\\t%u") != null);
    // stable sorted table by c_name: z_main, z_never, z_unused? only these 3.
    const main_pos = std.mem.indexOf(u8, c, "\"z_main\"").?;
    const never_pos = std.mem.indexOf(u8, c, "\"z_never\"").?;
    const used_pos = std.mem.indexOf(u8, c, "\"z_used\"").?;
    try std.testing.expect(main_pos < never_pos and never_pos < used_pos);
    // each body increments its counter
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_counts[0]++;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "z_cov_counts[2]++;") != null);
    // default path stays untouched
    const plain = try t.emitProgram(file);
    try std.testing.expect(std.mem.indexOf(u8, plain, "z_cov_counts") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "z_cov_lines") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "z_cov_br_") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Z_COVERAGE_FILE") == null);
}

test "codegen: M3-11 error payload slot in error-union struct" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorPayloadFile());
    try std.testing.expect(std.mem.indexOf(u8, c, "_Alignas(8) uint8_t z_payload[16]") != null);
}

test "codegen: M3-11 return error.X(v) writes payload slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorPayloadFile());
    try std.testing.expect(std.mem.indexOf(u8, c, "z_payload") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "error.not_found") == null);
}

test "codegen: M3-11 payload-less error return clears slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorPayloadFile());
    try std.testing.expect(std.mem.indexOf(u8, c, ".z_payload = {0}") != null);
}

test "codegen: M3-11 try copies whole error union (payload preserved)" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorPayloadFile());
    // relay's try error branch returns the whole tagged struct, not just .err.
    const relay = testRegion(c, "z_relay(void) {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, relay, "memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, relay, ".z_payload") != null);
    try std.testing.expect(std.mem.indexOf(u8, relay, ".err;") != null);
}

test "codegen: M3-11 catch binding + match reads payload from slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorPayloadFile());
    const handle = testRegion(c, "int32_t z_handle(void) {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, handle, "memcpy(&code,") != null or std.mem.indexOf(u8, handle, "memcpy(&z_code,") != null);
    try std.testing.expect(std.mem.indexOf(u8, handle, "memcpy(") != null);
}

test "codegen: M3-11 payload runtime — construct/try/catch/match" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorPayloadFile());
    try t.compileRun(c, "7\n");
}

test "codegen: M3-12 void error union carries payload slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorVoidStrFile());
    try std.testing.expect(std.mem.indexOf(u8, c, "typedef struct { uint32_t err; _Alignas(8) uint8_t z_payload[16]; } ze_void;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "ze_void z_open_v(void);") != null);
}

test "codegen: M3-12 void error payload return writes slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorVoidStrFile());
    const open_v = testRegion(c, "z_open_v(void) {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, open_v, "memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, open_v, "sizeof(int32_t)") != null);
}

test "codegen: M3-12 void try propagates payload slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorVoidStrFile());
    const relay = testRegion(c, "z_relay_v(void) {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, relay, ".z_payload, z_te") != null or std.mem.indexOf(u8, relay, "memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, relay, "memcpy(") != null);
}

test "codegen: M3-12 void catch preserves payload slot" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorVoidStrFile());
    const main = testRegion(c, "z_main(void) {") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, main, "uint8_t z_ep") != null);
    try std.testing.expect(std.mem.indexOf(u8, main, "memcpy(z_ep") != null);
}

test "codegen: M3-12 str payload writes str view and match reads it" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorVoidStrFile());
    try std.testing.expect(std.mem.indexOf(u8, c, "sizeof(zstr)") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "memcpy(&msg,") != null);
}

test "codegen: M3-12 void+str payload generated C compiles/runs" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorVoidStrFile());
    try t.compileRun(c, "");
}

test "codegen: M3-15 comptime block integer literal" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    var ctx = try types.TypeCtx.init(t.alloc);
    var prog = types.Program.init(t.alloc, &ctx);
    const i32t = t.namedTy("i32");
    const i64t = t.namedTy("i64");
    const ce = t.comptimeBlockExpr();
    const tid = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    try prog.expr_types.put(ce, tid);
    try prog.comptime_values.put(ce, .{ .is_bool = false, .int_value = 42 });
    const x = t.ident("x");
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(t.arenaStmts(&[_]*ast.Stmt{
        t.letStmt("x", i32t, ce, false),
        t.exprStmt(t.builtin("@print_i", t.exprs(&[_]*ast.Expr{t.cast(x, i64t)}))),
    }), null), &[_][]const u8{});
    const c = try t.emitProgramWithProgram(t.file(t.arenaItems(&[_]ast.Item{.{ .fn_decl = main }})), &prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "= 42;") != null);
}

test "codegen: M3-15 comptime block bool literal" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    var ctx = try types.TypeCtx.init(t.alloc);
    var prog = types.Program.init(t.alloc, &ctx);
    const ce = t.comptimeBlockExpr();
    const tid = try ctx.add(.{ .bool_ = {} });
    try prog.expr_types.put(ce, tid);
    try prog.comptime_values.put(ce, .{ .is_bool = true, .bool_value = true });
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(t.arenaStmts(&[_]*ast.Stmt{
        t.letStmt("b", t.namedTy("bool"), ce, false),
    }), null), &[_][]const u8{});
    const c = try t.emitProgramWithProgram(t.file(t.arenaItems(&[_]ast.Item{.{ .fn_decl = main }})), &prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "= true;") != null);
}

test "codegen: M3-15 comptime block usize/i32 types" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    var ctx = try types.TypeCtx.init(t.alloc);
    var prog = types.Program.init(t.alloc, &ctx);
    const ce = t.comptimeBlockExpr();
    const tid = try ctx.add(.{ .int = .{ .bits = 64, .signed = false } });
    try prog.expr_types.put(ce, tid);
    try prog.comptime_values.put(ce, .{ .int_value = 123456789 });
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(t.arenaStmts(&[_]*ast.Stmt{
        t.letStmt("n", t.namedTy("usize"), ce, false),
    }), null), &[_][]const u8{});
    const c = try t.emitProgramWithProgram(t.file(t.arenaItems(&[_]ast.Item{.{ .fn_decl = main }})), &prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "n = 123456789;") != null);
}

test "codegen: M3-15 comptime block missing value -> E0901" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    var ctx = try types.TypeCtx.init(t.alloc);
    var prog = types.Program.init(t.alloc, &ctx);
    const ce = t.comptimeBlockExpr();
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(t.arenaStmts(&[_]*ast.Stmt{
        t.letStmt("x", t.namedTy("i32"), ce, false),
    }), null), &[_][]const u8{});
    const file = t.file(t.arenaItems(&[_]ast.Item{.{ .fn_decl = main }}));
    try testing.expectError(error.CodegenFailed, t.emitProgramWithProgram(file, &prog));
}

test "codegen: M3-22 comptime array global const -> static const array" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const f = try t.comptimeArrayProgram(&[_]i128{ 1, 2, 3, 4 }, true, 4);
    const c = try t.emitProgramWithProgram(f.file, f.prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "static const int32_t zconst_main_TBL[4] = {1, 2, 3, 4};") != null);
}

test "codegen: unannotated int const takes the checker-inferred 64-bit type" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    var ctx = try types.TypeCtx.init(t.alloc);
    var prog = types.Program.init(t.alloc, &ctx);
    const i64_id = try ctx.add(.{ .int = .{ .bits = 64, .signed = true } });
    const cint_id = try ctx.add(.comptime_int);
    const big = t.intLit("5000000000");
    const cd = try t.alloc.create(ast.ConstDecl);
    cd.* = .{ .name = "BIG", .ty = null, .value = big, .span = .{} };
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, null, t.block(t.arenaStmts(&[_]*ast.Stmt{}), null), &[_][]const u8{});
    const f = t.file(t.arenaItems(&[_]ast.Item{
        .{ .const_decl = cd },
        .{ .fn_decl = main },
    }));
    // Exactly what `checker.checkConsts` records for `const BIG = 5000000000;`
    // after the inference ladder: bare `comptime_int` initializer, `i64` const.
    try prog.expr_types.put(big, cint_id);
    try prog.consts.put("BIG", .{ .name = "BIG", .ty = i64_id });
    const c = try t.emitProgramWithProgram(f, &prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "static const int64_t zconst_main_BIG = 5000000000;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "static const int32_t zconst_main_BIG") == null);
}

test "codegen: M3-22 comptime array local -> compound literal raw array" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const f = try t.comptimeArrayProgram(&[_]i128{ 5, 6, 7, 8 }, true, 4);
    const c = try t.emitProgramWithProgram(f.file, f.prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "int32_t xs[4] = (int32_t[4]){5, 6, 7, 8};") != null);
}

test "codegen: M3-22 comptime array negative elements" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const f = try t.comptimeArrayProgram(&[_]i128{ -7, 0, 9, -12 }, true, 4);
    const c = try t.emitProgramWithProgram(f.file, f.prog);
    try std.testing.expect(std.mem.indexOf(u8, c, "(-7)") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "(-12)") != null);
}

test "codegen: M3-22 comptime array missing/length mismatch -> E0901" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const missing = try t.comptimeArrayProgram(&[_]i128{ 1, 2, 3, 4 }, false, 4);
    try testing.expectError(error.CodegenFailed, t.emitProgramWithProgram(missing.file, missing.prog));
    const wrong_len = try t.comptimeArrayProgram(&[_]i128{ 1, 2, 3 }, true, 4);
    try testing.expectError(error.CodegenFailed, t.emitProgramWithProgram(wrong_len.file, wrong_len.prog));
}

test "codegen: M3-28 struct payload construction writes sizeof memcpy + fit assert" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorAggregateFile());
    try std.testing.expect(std.mem.indexOf(u8, c, "_Static_assert(sizeof(z_Pair) <= 16u") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "_Static_assert(_Alignof(z_Pair) <= 8u") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "memcpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "sizeof(z_Pair)") != null);
}

test "codegen: M3-28 struct payload try/catch/match binding memcpy" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorAggregateFile());
    // try/catch copies the whole 16-byte slot; match reads with sizeof(Pair).
    try std.testing.expect(std.mem.indexOf(u8, c, "z_payload, 16") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "memcpy(&p,") != null);
}

test "codegen: M3-28 fixed array payload construction/read" {
    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const c = try t.emitProgram(t.errorAggregateFile());
    try std.testing.expect(std.mem.indexOf(u8, c, "_Static_assert(sizeof(za4_int32_t) <= 16u") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "sizeof(za4_int32_t)") != null);
    try t.compileRun(c, "33");
}

test "codegen: M3-198 mixed-width arithmetic keeps the wider integer width" {
    // `i32 x i64 -> i64`; the left operand must not decide the helper width.
    const i64ty = Ty{ .int = .{ .bits = 64, .signed = true } };
    const u8ty = Ty{ .int = .{ .bits = 8, .signed = false } };
    try std.testing.expectEqual(@as(?Ty, i64ty), unifyIntTy(i32Ty(), i64ty));
    try std.testing.expectEqual(@as(?Ty, i64ty), unifyIntTy(i64ty, i32Ty()));
    try std.testing.expectEqual(@as(?Ty, i64ty), unifyIntTy(u8ty, i64ty));
    try std.testing.expectEqual(@as(?Ty, i32Ty()), unifyIntTy(u8ty, i32Ty()));
    // Non-integer sides keep the caller's fallback (floats, pointers, bools).
    try std.testing.expect(unifyIntTy(i32Ty(), Ty.str) == null);
    try std.testing.expect(unifyIntTy(Ty.bool_, i32Ty()) == null);

    var t: TestBuilder = undefined;
    t.init();
    defer t.deinit();
    const i64t = t.namedTy("i64");
    // fn literal_minus(a: i64) -> i64 { let x: i64 = 0 - a; return x; }
    const f = t.fnDeclPtr("literal_minus", &[_]ast.Param{.{ .name = "a", .ty = i64t, .span = .{} }}, i64t, t.block(&[_]*ast.Stmt{
        t.letStmt("x", i64t, t.binary(.sub, t.intLit("0"), t.ident("a")), false),
        t.retStmt(t.ident("x")),
    }, null), &[_][]const u8{});
    const main = t.fnDeclPtr("main", &[_]ast.Param{}, t.errUnionTy(t.namedTy("void")), t.block(&[_]*ast.Stmt{}, null), &[_][]const u8{});
    const c = try t.emitProgram(t.file(&[_]ast.Item{
        .{ .fn_decl = f },
        .{ .fn_decl = main },
    }));
    const r = testRegion(c, "int64_t z_literal_minus(int64_t a) {") orelse return error.TestUnexpectedResult;
    // 0 - a is i64: the 32-bit helper used to truncate `a` to int32_t.
    try std.testing.expect(std.mem.indexOf(u8, r, "zrt_sub_i32(") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "zrt_sub_i64(0, a)") != null);
}
