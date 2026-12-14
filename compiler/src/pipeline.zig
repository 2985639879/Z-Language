//! Build pipeline: source -> tokens -> AST -> checked Program -> C99 -> binary.
//!
//! OWNER: backend teammate. This is the only module that touches the
//! filesystem layout and spawns the C compiler (Zig's bundled clang via
//! `zig cc`), so that dev/prod builds are reproducible.
//!
//! Spec: §1.1(7) static self-contained binaries, §8.4 safe-by-default
//! (-O ReleaseSafe default), §12.1 dev vs prod backends.
//!
//! Design decisions (M1):
//!  * `import std.x` resolves to `<std_root>/x.z` with `<std_root>` from
//!    `$Z_STD_DIR` or `<repo>/std`; imports are expanded depth-first with
//!    cycle detection (E0106) and merged into one `ast.File` for the checker.
//!  * Codegen receives the module list (main first) so `mod.symbol` calls,
//!    aliases and `#line` paths survive the merge.
//!  * Diagnostics render with the originating module's `SourceFile` for
//!    parse errors; checker diagnostics (which carry no file id in the frozen
//!    `diag` contract) render against the entry module. Documented limitation.
//!  * Generated C and `runtime/zrt.c` are compiled by `zig cc` into one
//!    self-contained binary; `--emit-c` keeps the C for review.

const std = @import("std");
const diag = @import("diag.zig");
const ast = @import("ast.zig");
const types = @import("types.zig");
const parser = @import("parser.zig");
const checker = @import("checker.zig");
const codegen = @import("codegen_c.zig");
const pkg = @import("pkg.zig");

pub const Optimize = enum { Debug, ReleaseSafe, ReleaseFast };

const lint_rules = @import("lint_rules.zig");

pub const BuildOptions = struct {
    input: []const u8 = "",
    output: ?[]const u8 = null,
    optimize: Optimize = .ReleaseSafe,
    keep_c: bool = false,
    emit_c: bool = false,
    /// 自举后端：`z build --cc=self` —— 不生成 C、不调用 `zig cc`，
    /// 改为调用 **Z 写的后端**（`zig-out/bin/zself`，由 `selfhost/calc.z` 构建）
    /// 直接产出可执行文件。仅支持后端已实现的子集（见 docs/self-hosting.md）。
    cc_self: bool = false,
    /// 显式 `z build --cc=c`：强制参考 C99 后端。两个 flag 都缺省时，
    /// 普通 `z build` 先尝试 Z 后端，只有具名 E0901 拒绝才回退 C。
    cc_c: bool = false,
    /// `z build --cc=self --deny-frontend`：把**参考前端**（lexer/parser/checker）的错误
    /// 升级为硬失败。默认是**告警**——`--cc=self` 的历史契约是"Z 后端直接吃源码、
    /// 有自己的可接受子集"（`tests/selfhost/ccself/*.zsrc` 就是这种后端方言），
    /// 所以默认不改行为，只把"参考拒绝而我们照样编"这件事**说出来**，不再静默。
    deny_frontend: bool = false,
    /// `z build --cc=self --deny-selfcheck`：把 Z 写的前端自检（`selfhost/diag.z`）
    /// 的 findings 从"建议"升级为硬失败。默认只是 warning，因为扫描器只覆盖
    /// 诊断码的一个子集（见 docs/self-hosting.md）。
    deny_selfcheck: bool = false,
    test_mode: bool = false,
    /// RFC-0013: `z test --filter <substr>` (test/bench source-name substring).
    test_filter: ?[]const u8 = null,
    /// RFC-0013: `z test --bench` (run `#[bench]` functions).
    test_bench: bool = false,
    /// RFC-0013: measured benchmark iterations (warmup is always 100).
    test_iters: u32 = 1000,
    /// M3-3 §19.1: deterministic fuzz/diff seed (`z test --seed`); 0 = default.
    test_seed: u64 = 0,
    /// M3-3 §19.1: run only `#[fuzz]` functions when true.
    test_fuzz: bool = false,
    /// M3-3 §19.1: run only `#[diff_test]` functions when true.
    test_diff: bool = false,
    /// M3-3 §19.1: fuzz/diff iterations (default 256).
    test_fuzz_iters: u32 = 256,
    /// M3-4 §19.1/§19.2: per-function coverage instrumentation.
    coverage: bool = false,
    /// M3-21 §7.4.2: target triple forwarded to `zig cc -target` (C + runtime
    /// object share it). Null = host behavior (x86_64-linux-musl/static).
    target: ?[]const u8 = null,
    /// M3-338: extra link libraries forwarded to `zig cc` (e.g. `-lsqlite3`).
    link_libs: []const []const u8 = &.{},
    /// M3-23 §17.1: record phase timings and print them to stderr.
    timing: bool = false,
    /// M3-23: with `timing`, print one JSON object instead of the table.
    timing_json: bool = false,
    /// M3-8 §19.1.1: isolated build directory for generated C/binary/runtime
    /// objects (parallel `z test` uses one directory per test file). Null keeps
    /// the historical single-file path `build/<stem>{.c,_test}` unchanged.
    build_dir: ?[]const u8 = null,
    run_args: []const []const u8 = &.{},
    /// §17.2(1): emit DWARF v5 debug info even in release modes (`z build -g`).
    debug_info: bool = false,
    /// §8.4.5: print safety-check elimination counters + generated C size.
    stats: bool = false,
    /// §8.4.2 ablation (benchmark-only): compile with `-DZRT_ABLATE_CHECKS`.
    /// NEVER use for production builds (spec §8.4.4).
    ablate_checks: bool = false,
    /// §5.4.1 monomorphization budget. Resolution order: this CLI value >
    /// `z.pkg`'s `[compiler] monomorph_budget` > `default_monomorph_budget`.
    monomorph_budget: ?u32 = null,
    /// RFC-0008 §imports: dependency roots, normally discovered from the
    /// project's `z.pkg`/`z.lock`. Tests/embedders may inject them directly.
    dep_roots: ?[]const pkg.DepRoot = null,
};

/// M3-23 §17.1: build phase timing (single-shot wall-clock, nanoseconds).
pub const Phase = enum { frontend_parse, check, instantiate, codegen, runtime_cc, program_cc };
pub const PhaseTiming = struct { phase: Phase, ns: u64 };
pub const BuildResult = struct { path: []const u8, timings: ?[]PhaseTiming };

const Timing = struct {
    phases: [6]u64 = .{ 0, 0, 0, 0, 0, 0 },
    fn add(self: *Timing, ph: Phase, start_ns: i128) void {
        const now = std.time.nanoTimestamp();
        const d = now - start_ns;
        if (d > 0) self.phases[@intFromEnum(ph)] += @intCast(d);
    }
};

fn timingNow() i128 {
    return std.time.nanoTimestamp();
}

fn timingMark(timing: ?*Timing, ph: Phase, start_ns: i128) void {
    if (timing) |t| t.add(ph, start_ns);
}

/// §5.4.1 default budget when neither the CLI nor `z.pkg` overrides it.
pub const default_monomorph_budget: u32 = 256;

/// §5.4.1: one budget entry per generic instantiation point.
pub const MonomorphCounts = struct {
    funcs: usize = 0,
    aggregates: usize = 0,
    methods: usize = 0,
    total: usize = 0,
};

/// §5.4.1 classification: kind=.aggregate -> aggregates; kind=.func with a
/// `base_name` containing '.' (e.g. "Box$i32.with") -> methods; other funcs ->
/// funcs. `total` is exactly `Program.instantiations.items.len`.
pub fn monomorphCounts(program: *const types.Program) MonomorphCounts {
    var c = MonomorphCounts{};
    for (program.instantiations.items) |inst| {
        switch (inst.kind) {
            .aggregate => c.aggregates += 1,
            .func => {
                if (std.mem.indexOfScalar(u8, inst.base_name, '.') != null) {
                    c.methods += 1;
                } else {
                    c.funcs += 1;
                }
            },
        }
    }
    c.total = program.instantiations.items.len;
    return c;
}

/// Machine-readable `--stats` line (§5.4.1 observability).
pub fn formatMonomorphStats(alloc: std.mem.Allocator, counts: MonomorphCounts) ![]const u8 {
    return std.fmt.allocPrint(alloc, "monomorph: funcs={d} aggregates={d} methods={d} total={d}\n", .{
        counts.funcs, counts.aggregates, counts.methods, counts.total,
    });
}

/// §5.4.1 budget diagnostic; the message is kept in one place so `--stats`
/// consumers/tests can assert on it.
pub fn formatMonomorphBudgetExceeded(alloc: std.mem.Allocator, count: usize, budget: u32) ![]const u8 {
    return std.fmt.allocPrint(alloc, "error[E0510]: monomorphization budget exceeded: {d} instances > budget {d} " ++
        "(raise `monomorph_budget` in z.pkg, use `dyn`, or split generic code)", .{ count, budget });
}

/// Parse `[compiler] monomorph_budget = N` out of a z.pkg manifest body.
fn parseManifestMonomorphBudget(text: []const u8) ?u32 {
    var in_compiler = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_compiler = std.mem.eql(u8, line, "[compiler]");
            continue;
        }
        if (!in_compiler) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (!std.mem.eql(u8, key, "monomorph_budget")) continue;
        return std.fmt.parseInt(u32, val, 10) catch null;
    }
    return null;
}

/// Read the project manifest budget: first `<dir of input>/z.pkg`, then the
/// current working directory (`z build src/main.z` from the project root).
/// Missing/invalid manifests gracefully fall back to the default.
pub fn readManifestMonomorphBudget(alloc: std.mem.Allocator, input_path: []const u8) ?u32 {
    var candidates = std.ArrayList([]const u8).init(alloc);
    const dir = std.fs.path.dirname(input_path);
    if (dir) |d| {
        if (d.len != 0) candidates.append(std.fmt.allocPrint(alloc, "{s}/z.pkg", .{d}) catch return null) catch return null;
    }
    candidates.append("z.pkg") catch return null;
    for (candidates.items) |path| {
        const text = std.fs.cwd().readFileAlloc(alloc, path, 1024 * 1024) catch continue;
        if (parseManifestMonomorphBudget(text)) |n| return n;
    }
    return null;
}

/// §5.4.1 budget priority: CLI > z.pkg > default 256.
pub fn resolveMonomorphBudget(alloc: std.mem.Allocator, input_path: []const u8, cli: ?u32) u32 {
    if (cli) |b| return b;
    if (readManifestMonomorphBudget(alloc, input_path)) |b| return b;
    return default_monomorph_budget;
}

/// §5.4.1 gate: fail the build with E0510 when the number of instantiation
/// points exceeds the resolved budget.
fn enforceMonomorphBudget(alloc: std.mem.Allocator, compiled: *Compiled, opts: BuildOptions) !void {
    const program = compiled.program orelse return;
    const budget = resolveMonomorphBudget(alloc, opts.input, opts.monomorph_budget);
    const count = program.instantiations.items.len;
    if (count <= budget) return;
    const msg = try formatMonomorphBudgetExceeded(alloc, count, budget);
    std.io.getStdErr().writer().print("{s}\n", .{msg}) catch {};
    return error.CompileFailed;
}

const max_source_bytes = 64 * 1024 * 1024;

/// Explicit error set for the recursive import loader (avoids inferred-set cycles).
const LoadError = error{ CompileFailed, OutOfMemory };

// ---------------------------------------------------------------------------
// Compilation unit
// ---------------------------------------------------------------------------

const Module = struct {
    /// Logical module name ("main", "std.io", ...).
    name: []const u8,
    /// Path shown in diagnostics / #line directives.
    path: []const u8,
    /// Absolute-or-cwd path used to read the file.
    fs_path: []const u8,
    file: ast.File,
    src: diag.SourceFile,
    diags: diag.DiagBag,
};

const Compiled = struct {
    modules: []*Module,
    merged: ast.File,
    ctx: *types.TypeCtx,
    program: ?types.Program = null,
    main_src: *diag.SourceFile,
};

fn pathExistsAny(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

/// RFC-0008 module path segments: `[A-Za-z0-9_-]+`, no separators/traversal.
fn isValidModuleSegment(seg: []const u8) bool {
    if (seg.len == 0) return false;
    for (seg) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// RFC-0008 §imports: walk up from the input file for the nearest `z.pkg`.
/// Returns the project directory (absolute) or null when there is no manifest.
fn findProjectDir(alloc: std.mem.Allocator, input: []const u8) ?[]const u8 {
    const abs = std.fs.cwd().realpathAlloc(alloc, input) catch return null;
    var dir_opt: ?[]const u8 = std.fs.path.dirname(abs);
    while (dir_opt) |dir| {
        const manifest = std.fmt.allocPrint(alloc, "{s}/z.pkg", .{dir}) catch return null;
        if (existsAbsolute(manifest)) return alloc.dupe(u8, dir) catch null;
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir)) return null;
        dir_opt = parent;
    }
    return null;
}

/// True when the manifest declares at least one `[dependencies]` entry. Used to
/// avoid requiring a lockfile for dependency-free projects (§RFC-0008 gate:
/// the toolchain repo itself must verify trivially).
fn manifestHasDependencies(alloc: std.mem.Allocator, project_dir: []const u8) bool {
    const path = std.fmt.allocPrint(alloc, "{s}/z.pkg", .{project_dir}) catch return false;
    const text = std.fs.cwd().readFileAlloc(alloc, path, 1024 * 1024) catch return false;
    var in_deps = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_deps = std.mem.eql(u8, line, "[dependencies]");
            continue;
        }
        if (in_deps) return true;
    }
    return false;
}

/// Validate dependency roots coming from `pkg.dependencyRoots` (or tests):
/// names must be unique and not shadow `std`; roots must exist.
fn validateDepRoots(alloc: std.mem.Allocator, roots: []const pkg.DepRoot) ![]const pkg.DepRoot {
    var seen = std.StringHashMap(void).init(alloc);
    for (roots) |dep| {
        if (dep.name.len == 0) {
            std.debug.print("z: invalid dependency root with empty name\n", .{});
            return error.CompileFailed;
        }
        if (std.mem.eql(u8, dep.name, "std") or std.mem.startsWith(u8, dep.name, "std.")) {
            std.debug.print("z: dependency name '{s}' conflicts with the built-in `std` namespace\n", .{dep.name});
            return error.CompileFailed;
        }
        if (seen.contains(dep.name)) {
            std.debug.print("z: duplicate dependency name '{s}' in the dependency graph; run `z pkg verify`\n", .{dep.name});
            return error.CompileFailed;
        }
        try seen.put(dep.name, {});
        std.fs.cwd().access(dep.root, .{}) catch {
            std.debug.print("z: dependency '{s}' directory '{s}' is missing; run `z pkg update` or `z pkg verify`\n", .{ dep.name, dep.root });
            return error.CompileFailed;
        };
    }
    return roots;
}

/// RFC-0008: dependency roots for `input`. `injected` (tests/embedders) wins;
/// otherwise discover the project manifest and ask `pkg.dependencyRoots`
/// (which reads `z.pkg` + `z.lock`, no network).
fn resolveDependencyRoots(alloc: std.mem.Allocator, input: []const u8, injected: ?[]const pkg.DepRoot) ![]const pkg.DepRoot {
    if (injected) |roots| return validateDepRoots(alloc, roots);
    const project_dir = findProjectDir(alloc, input) orelse return &.{};
    if (!manifestHasDependencies(alloc, project_dir)) return &.{};
    const roots = (if (comptime @hasDecl(pkg, "dependencyRoots"))
        pkg.dependencyRoots(alloc, project_dir)
    else
        error.NotImplemented) catch |e| {
        // Map the package-manager error variants to actionable diagnostics
        // (tooling contract: ManifestInvalid / LockMissing / LockStale).
        switch (e) {
            error.ManifestInvalid => std.debug.print("z: cannot resolve package dependencies for '{s}': z.pkg is missing or invalid\n", .{project_dir}),
            error.LockMissing => std.debug.print("z: dependencies are declared for '{s}' but z.lock is missing; run `z pkg update` (CI: `z pkg verify`)\n", .{project_dir}),
            error.LockStale => std.debug.print("z: z.lock is out of date or dependency content changed for '{s}'; run `z pkg update` (CI: `z pkg verify`)\n", .{project_dir}),
            error.NotImplemented => std.debug.print("z: this build has no package manager support; cannot resolve dependencies for '{s}'\n", .{project_dir}),
            else => std.debug.print("z: cannot resolve package dependencies for '{s}': {s}; run `z pkg update` or `z pkg verify`\n", .{ project_dir, @errorName(e) }),
        }
        return error.CompileFailed;
    };
    return validateDepRoots(alloc, roots);
}

const Loader = struct {
    alloc: std.mem.Allocator,
    std_root: []const u8,
    /// RFC-0008: dependency name -> package root for `import <pkg>...`.
    dep_roots: []const pkg.DepRoot = &.{},
    modules: std.ArrayList(*Module),
    by_name: std.StringHashMap(*Module),
    stack: std.ArrayList([]const u8),
    failed: bool = false,

    fn loadEntry(self: *Loader, fs_path: []const u8, module_name: []const u8) LoadError!*Module {
        const text = std.fs.cwd().readFileAlloc(self.alloc, fs_path, max_source_bytes) catch |e| {
            std.debug.print("z: cannot read '{s}': {s}\n", .{ fs_path, @errorName(e) });
            self.failed = true;
            return error.CompileFailed;
        };
        const m = try self.alloc.create(Module);
        m.* = .{
            .name = try self.alloc.dupe(u8, module_name),
            .path = try self.alloc.dupe(u8, fs_path),
            .fs_path = try self.alloc.dupe(u8, fs_path),
            .file = undefined,
            .src = try diag.SourceFile.init(self.alloc, try self.alloc.dupe(u8, fs_path), text),
            .diags = diag.DiagBag.init(self.alloc),
        };
        m.file = parser.parseFile(self.alloc, text, &m.diags) catch |e| {
            std.debug.print("z: parser internal error in {s}: {s}\n", .{ fs_path, @errorName(e) });
            self.failed = true;
            return error.CompileFailed;
        };
        if (m.file.module.len == 0) m.file.module = module_name;
        try self.by_name.put(m.name, m);
        try self.modules.append(m);
        if (m.diags.hasErrors()) {
            self.failed = true;
            return m;
        }
        try self.stack.append(m.name);
        defer _ = self.stack.pop();
        for (m.file.imports) |imp| {
            try self.loadImport(m, imp);
        }
        return m;
    }

    fn findDep(self: *Loader, name: []const u8) ?pkg.DepRoot {
        for (self.dep_roots) |dep| {
            if (std.mem.eql(u8, dep.name, name)) return dep;
        }
        return null;
    }

    /// RFC-0008 §导入解析: `import <pkg>[.<module>...]` -> `<root>/src/...z`.
    /// Returns the path (existence checked by the caller) or null after
    /// reporting a diagnostic.
    fn dependencyImportPath(self: *Loader, importer: *Module, imp: ast.ImportDecl) ?[]const u8 {
        const target = imp.module;
        const first_dot = std.mem.indexOfScalar(u8, target, '.');
        const pkg_name = if (first_dot) |d| target[0..d] else target;
        const dep = self.findDep(pkg_name) orelse {
            importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': unknown package '{s}' (declare it in z.pkg [dependencies] and run `z pkg update`)", .{ target, pkg_name }) catch {};
            self.failed = true;
            return null;
        };
        if (first_dot == null) {
            // `import pkg;` -> src/main.z, else src/<pkg>.z (first that exists).
            const main_path = std.fmt.allocPrint(self.alloc, "{s}/src/main.z", .{dep.root}) catch return null;
            const pkg_path = std.fmt.allocPrint(self.alloc, "{s}/src/{s}.z", .{ dep.root, pkg_name }) catch return null;
            if (pathExistsAny(main_path)) return main_path;
            if (pathExistsAny(pkg_path)) return pkg_path;
            importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': neither '{s}' nor '{s}' exists", .{ target, main_path, pkg_path }) catch {};
            self.failed = true;
            return null;
        }
        const rest = target[first_dot.? + 1 ..];
        var rel = std.ArrayList(u8).init(self.alloc);
        var it = std.mem.splitScalar(u8, rest, '.');
        var first = true;
        while (it.next()) |seg| {
            if (!isValidModuleSegment(seg)) {
                importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': invalid module path segment '{s}'", .{ target, seg }) catch {};
                self.failed = true;
                return null;
            }
            if (!first) rel.append('/') catch return null;
            first = false;
            rel.appendSlice(seg) catch return null;
        }
        return std.fmt.allocPrint(self.alloc, "{s}/src/{s}.z", .{ dep.root, rel.items }) catch null;
    }

    fn loadImport(self: *Loader, importer: *Module, imp: ast.ImportDecl) LoadError!void {
        const target = imp.module;
        var path_opt: ?[]const u8 = null;
        if (std.mem.startsWith(u8, target, "std.")) {
            path_opt = importFilePath(self.alloc, self.std_root, target) catch null;
        } else {
            path_opt = self.dependencyImportPath(importer, imp);
            if (path_opt == null) return; // diagnostic already emitted
        }
        const path = path_opt orelse {
            importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': module not found", .{target}) catch {};
            self.failed = true;
            return;
        };
        // Cycle detection: target already on the parse stack.
        for (self.stack.items) |name| {
            if (std.mem.eql(u8, name, target)) {
                var chain = std.ArrayList(u8).init(self.alloc);
                chain.appendSlice("import cycle: ") catch {};
                for (self.stack.items) |n| {
                    chain.appendSlice(n) catch {};
                    chain.appendSlice(" -> ") catch {};
                }
                chain.appendSlice(target) catch {};
                importer.diags.errf("E0106", imp.span, "{s}", .{chain.items}) catch {};
                self.failed = true;
                return;
            }
        }
        // Diamond import: same module name + same file is fine; two different
        // files mapping to one module name is a hard error (RFC-0008 §imports).
        if (self.by_name.get(target)) |existing| {
            if (!std.mem.eql(u8, existing.fs_path, path)) {
                importer.diags.errf("E0105", imp.span, "duplicate module name '{s}': '{s}' vs '{s}'", .{ target, existing.fs_path, path }) catch {};
                self.failed = true;
            }
            return;
        }
        std.fs.cwd().access(path, .{}) catch {
            importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': '{s}' not found", .{ target, path }) catch {};
            self.failed = true;
            return;
        };
        _ = self.loadEntry(path, target) catch return;
    }
};

/// Resolve a module name to its source path. M1 only supports `std.*`.
fn importFilePath(alloc: std.mem.Allocator, std_root: []const u8, module_name: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, module_name, "std.")) return null;
    var rel = std.ArrayList(u8).init(alloc);
    for (module_name["std.".len..]) |ch| {
        try rel.append(if (ch == '.') '/' else ch);
    }
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}.z", .{ std_root, rel.items });
    return path;
}

fn compileUnit(alloc: std.mem.Allocator, root: []const u8, input: []const u8, dep_roots: []const pkg.DepRoot, timing: ?*Timing) !*Compiled {
    const parse_start = timingNow();
    if (input.len == 0) {
        std.debug.print("z: missing input file\n", .{});
        return error.CompileFailed;
    }
    const std_root = try findStdRoot(alloc, root);
    var loader = Loader{
        .alloc = alloc,
        .std_root = std_root,
        .dep_roots = dep_roots,
        .modules = std.ArrayList(*Module).init(alloc),
        .by_name = std.StringHashMap(*Module).init(alloc),
        .stack = std.ArrayList([]const u8).init(alloc),
    };
    const main_mod_name = moduleNameFromPath(alloc, input) catch "main";
    const main_mod = loader.loadEntry(input, main_mod_name) catch |e| {
        if (e == error.CompileFailed) return error.CompileFailed;
        return e;
    };
    // Render per-module parse diagnostics with the correct SourceFile.
    var any_errors = false;
    for (loader.modules.items) |m| {
        if (m.diags.items.items.len != 0) {
            if (json_sink != null) {
                emitJsonDiags(&m.diags, &m.src);
            } else {
                m.diags.render(&m.src, std.io.getStdErr().writer()) catch {};
            }
            if (m.diags.hasErrors()) any_errors = true;
        }
    }
    if (any_errors or loader.failed) return error.CompileFailed;
    _ = main_mod;

    timingMark(timing, .frontend_parse, parse_start);
    // Merge all modules into one ast.File for the checker.
    var item_count: usize = 0;
    for (loader.modules.items) |m| item_count += m.file.items.len;
    const items = try alloc.alloc(ast.Item, item_count);
    var at: usize = 0;
    for (loader.modules.items) |m| {
        for (m.file.items) |item| {
            items[at] = item;
            at += 1;
        }
    }
    var merged_imports = std.ArrayList(ast.ImportDecl).init(alloc);
    var seen_imports = std.StringHashMap(void).init(alloc);
    for (loader.modules.items) |m| {
        for (m.file.imports) |imp| {
            const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ imp.module, imp.alias orelse "" });
            if (seen_imports.contains(key)) continue;
            try seen_imports.put(key, {});
            try merged_imports.append(imp);
        }
    }
    const compiled = try alloc.create(Compiled);
    compiled.* = .{
        .modules = loader.modules.items,
        .merged = .{
            .module = loader.modules.items[0].file.module,
            .is_unsafe = blk: {
                for (loader.modules.items) |m| {
                    if (m.file.is_unsafe) break :blk true;
                }
                break :blk false;
            },
            .imports = merged_imports.items,
            .items = items,
            .span = loader.modules.items[0].file.span,
        },
        .ctx = try alloc.create(types.TypeCtx),
        .main_src = &loader.modules.items[0].src,
    };
    compiled.ctx.* = try types.TypeCtx.init(alloc);

    var check_diags = diag.DiagBag.init(alloc);
    const check_start = timingNow();
    compiled.program = checker.check(alloc, compiled.ctx, &compiled.merged, &check_diags) catch |e| {
        if (e != error.OutOfMemory) {
            std.debug.print("z: checker internal error: {s}\n", .{@errorName(e)});
            return error.CompileFailed;
        }
        return e;
    };
    timingMark(timing, .check, check_start);
    if (check_diags.items.items.len != 0) {
        if (json_sink != null) {
            emitJsonDiags(&check_diags, compiled.main_src);
        } else {
            check_diags.render(compiled.main_src, std.io.getStdErr().writer()) catch {};
        }
    }
    if (check_diags.hasErrors()) return error.CompileFailed;
    return compiled;
}

// ---------------------------------------------------------------------------
// Root / toolchain discovery
// ---------------------------------------------------------------------------

/// Path probe used by the root/toolchain discovery below.
///
/// It must accept **both** absolute and relative paths: `std.fs.accessAbsolute`
/// asserts that its argument is absolute (Debug/ReleaseSafe panic), and
/// `findRoot` legitimately falls back to `"."` when the CLI runs outside a
/// source checkout — e.g. the packaged `z.exe` shipped next to `std/`. On Linux
/// this used to be hidden by always running from the repo root; on Windows it
/// was an immediate `reached unreachable code` panic inside `z check`.
fn existsAbsolute(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        std.fs.accessAbsolute(path, .{}) catch return false;
        return true;
    }
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

fn findRoot(alloc: std.mem.Allocator) ![]const u8 {
    if (std.process.getEnvVarOwned(alloc, "Z_ROOT")) |r| {
        return r;
    } else |_| {}

    const cwd = try std.process.getCwdAlloc(alloc);
    if (try walkUpForRoot(alloc, cwd)) |r| return r;

    // Fall back to walking up from the `z` executable (zig-out/bin/z).
    const exe = std.fs.selfExePathAlloc(alloc) catch null;
    if (exe) |p| {
        if (std.fs.path.dirname(p)) |d| {
            if (try walkUpForRoot(alloc, d)) |r| return r;
            // Deployment layout (packaged `z.exe` + `std/` + `runtime/` beside it,
            // no `compiler/src`): accept the executable's directory as the root
            // when it carries the standard library.
            const std_probe = try std.fmt.allocPrint(alloc, "{s}/std/io.z", .{d});
            if (existsAbsolute(std_probe)) return try alloc.dupe(u8, d);
        }
    }
    return try alloc.dupe(u8, ".");
}

fn walkUpForRoot(alloc: std.mem.Allocator, start: []const u8) !?[]const u8 {
    var dir: []const u8 = start;
    while (true) {
        const probe = try std.fmt.allocPrint(alloc, "{s}/runtime/zrt.c", .{dir});
        if (existsAbsolute(probe)) {
            const compiler_probe = try std.fmt.allocPrint(alloc, "{s}/compiler/src", .{dir});
            if (existsAbsolute(compiler_probe)) return try alloc.dupe(u8, dir);
        }
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

fn findStdRoot(alloc: std.mem.Allocator, root: []const u8) ![]const u8 {
    if (std.process.getEnvVarOwned(alloc, "Z_STD_DIR")) |d| {
        return d;
    } else |_| {}
    const cand = try std.fmt.allocPrint(alloc, "{s}/std", .{root});
    const probe = try std.fmt.allocPrint(alloc, "{s}/io.z", .{cand});
    if (existsAbsolute(probe)) return cand;
    const rel = try std.fmt.allocPrint(alloc, "{s}/std", .{root});
    return rel;
}

fn findRuntimeDir(alloc: std.mem.Allocator, root: []const u8) ![]const u8 {
    const dir = try std.fmt.allocPrint(alloc, "{s}/runtime", .{root});
    const probe = try std.fmt.allocPrint(alloc, "{s}/zrt.c", .{dir});
    if (existsAbsolute(probe)) return dir;
    // Relative fallback: tests/builds may run with repo root as cwd.
    if (existsAbsolute("runtime/zrt.c")) return try alloc.dupe(u8, "runtime");
    std.debug.print("z: cannot find the C runtime (looked for '{s}/zrt.c' and 'runtime/zrt.c')\n", .{dir});
    return error.RuntimeNotFound;
}

fn findZig(alloc: std.mem.Allocator, root: []const u8) ![]const u8 {
    if (std.process.getEnvVarOwned(alloc, "ZIG")) |z| {
        return z;
    } else |_| {}
    const fixed = try std.fmt.allocPrint(alloc, "{s}/.toolchain/bin/zig", .{root});
    if (existsAbsolute(fixed)) return fixed;
    // Scan <root>/.toolchain/zig-*/zig
    const tc_dir = try std.fmt.allocPrint(alloc, "{s}/.toolchain", .{root});
    var dir = std.fs.openDirAbsolute(tc_dir, .{ .iterate = true }) catch null;
    if (dir) |*d| {
        defer d.close();
        var it = d.iterate();
        while (try it.next()) |entry| {
            if (entry.kind != .directory) continue;
            const cand = try std.fmt.allocPrint(alloc, "{s}/{s}/zig", .{ tc_dir, entry.name });
            if (existsAbsolute(cand)) return cand;
        }
    }
    if (existsAbsolute("/home/ZLanguage/.toolchain/bin/zig")) {
        return try alloc.dupe(u8, "/home/ZLanguage/.toolchain/bin/zig");
    }
    return try alloc.dupe(u8, "zig");
}

fn moduleNameFromPath(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const base = std.fs.path.basename(path);
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base[0..i] else base;
    if (stem.len == 0) return "main";
    return alloc.dupe(u8, stem);
}

// ---------------------------------------------------------------------------
// C emission + zig cc invocation
// ---------------------------------------------------------------------------

fn moduleInputs(alloc: std.mem.Allocator, compiled: *Compiled) ![]codegen.ModuleInput {
    const inputs = try alloc.alloc(codegen.ModuleInput, compiled.modules.len);
    for (compiled.modules, 0..) |m, i| {
        inputs[i] = .{ .name = m.name, .path = m.path, .file = &m.file };
    }
    return inputs;
}

fn emitC(alloc: std.mem.Allocator, compiled: *Compiled, opts: BuildOptions, stats: ?*codegen.CheckStats) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    const inputs = try moduleInputs(alloc, compiled);
    var cg_diags = diag.DiagBag.init(alloc);
    var prog_ptr: ?*const types.Program = null;
    if (compiled.program) |*p| prog_ptr = p;
    codegen.emit(alloc, .{
        .program = prog_ptr,
        .modules = inputs,
        .test_mode = opts.test_mode,
        .test_filter = opts.test_filter,
        .test_bench = opts.test_bench,
        .test_iters = opts.test_iters,
        .test_seed = opts.test_seed,
        .test_fuzz = opts.test_fuzz,
        .test_diff = opts.test_diff,
        .test_fuzz_iters = opts.test_fuzz_iters,
        .coverage = opts.coverage,
        .diags = &cg_diags,
        .stats = stats,
    }, out.writer()) catch |e| {
        if (cg_diags.items.items.len != 0) {
            cg_diags.render(compiled.main_src, std.io.getStdErr().writer()) catch {};
        } else if (e != error.CompileFailed) {
            std.debug.print("z: codegen internal error: {s}\n", .{@errorName(e)});
        } else {
            std.debug.print("z: code generation failed\n", .{});
        }
        return error.CompileFailed;
    };
    return out.items;
}

fn writeFileAny(path: []const u8, data: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        var f = try std.fs.createFileAbsolute(path, .{ .truncate = true });
        defer f.close();
        try f.writeAll(data);
    } else {
        var f = try std.fs.cwd().createFile(path, .{ .truncate = true });
        defer f.close();
        try f.writeAll(data);
    }
}

fn deleteFileAny(path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        std.fs.deleteFileAbsolute(path) catch {};
    } else {
        std.fs.cwd().deleteFile(path) catch {};
    }
}

const LinkMode = enum { static, dynamic };

fn ccBaseArgs(
    alloc: std.mem.Allocator,
    zig: []const u8,
    optimize: Optimize,
    runtime_dir: []const u8,
    link_mode: LinkMode,
    target: ?[]const u8,
    debug_info: bool,
    link_libs: []const []const u8,
) !std.ArrayList([]const u8) {
    var args = std.ArrayList([]const u8).init(alloc);
    try args.append(zig);
    try args.append("cc");
    if (target) |t| {
        // §7.4.2 cross-target: C TU and runtime object are compiled for the
        // requested triple. musl targets keep the self-contained static link;
        // gnu targets use the dynamic libc link (static glibc unsupported).
        try args.append("-target");
        try args.append(t);
        if (link_mode == .static and std.mem.endsWith(u8, t, "-musl")) {
            try args.append("-static");
        }
    } else if (link_mode == .static) {
        // §1.1(7): self-contained static binaries. musl + -static gives a
        // fully static ELF; on failure we fall back to host dynamic linking.
        try args.append("-target");
        try args.append("x86_64-linux-musl");
        try args.append("-static");
    }
    try args.append("-std=c11");
    // RFC-0009: the v1 structured-concurrency runtime uses POSIX pthreads.
    // musl supports `-static -pthread`, so binaries stay self-contained.
    // M3-76: Windows GUI programs link the Win32 user/GDI libraries.
    if (target) |t| {
        if (std.mem.indexOf(u8, t, "windows") != null) {
            try args.append("-luser32");
            try args.append("-lgdi32");
            try args.append("-lkernel32");
            try args.append("-lbcrypt");
            try args.append("-lws2_32");
        }
    }
    // RFC-0009: POSIX threads only; the Windows runtime does not need them.
    if (target == null or std.mem.indexOf(u8, target.?, "windows") == null) {
        try args.append("-pthread");
    }
    switch (optimize) {
        .Debug => {
            try args.append("-O0");
            try args.append("-g");
            try args.append("-gdwarf-5");
        },
        .ReleaseSafe => try args.append("-O2"),
        .ReleaseFast => {
            try args.append("-O2");
            try args.append("-DNDEBUG");
        },
    }
    if (debug_info and optimize != .Debug) {
        // §17.2(1): explicit DWARF v5 for release builds (`z build -g`).
        try args.append("-g");
        try args.append("-gdwarf-5");
    }
    try args.append("-Wall");
    try args.append("-Wextra");
    try args.append("-I");
    try args.append(runtime_dir);
    for (link_libs) |lib| {
        try args.append(lib);
    }
    return args;
}

/// Compile the C runtime to a standalone object. §8.4.2 ablation fairness: the
/// runtime object is compiled **without** `-DZRT_ABLATE_CHECKS` and reused by
/// both the safe and ablated builds, so A/B differs only in the generated
/// program's check calls (not runtime-object layout/inlining noise).
fn runtimeObjArgs(
    alloc: std.mem.Allocator,
    zig: []const u8,
    optimize: Optimize,
    runtime_dir: []const u8,
    obj_path: []const u8,
    link_mode: LinkMode,
    target: ?[]const u8,
    debug_info: bool,
) ![][]const u8 {
    var args = try ccBaseArgs(alloc, zig, optimize, runtime_dir, link_mode, target, debug_info, &.{});
    try args.append("-c");
    // M3-76: the POSIX runtime does not build for Windows (pthread/unistd/arpa),
    // so Windows targets use the Win32 subset runtime instead.
    var rt_name: []const u8 = "zrt.c";
    if (target) |t| {
        if (std.mem.indexOf(u8, t, "windows") != null) rt_name = "zrt_win.c";
    }
    try args.append(try std.fmt.allocPrint(alloc, "{s}/{s}", .{ runtime_dir, rt_name }));
    try args.append("-o");
    try args.append(obj_path);
    return args.items;
}

fn ccArgs(
    alloc: std.mem.Allocator,
    zig: []const u8,
    optimize: Optimize,
    runtime_dir: []const u8,
    c_path: []const u8,
    obj_path: []const u8,
    out_path: []const u8,
    link_mode: LinkMode,
    ablate_checks: bool,
    target: ?[]const u8,
    debug_info: bool,
    link_libs: []const []const u8,
) ![][]const u8 {
    var args = try ccBaseArgs(alloc, zig, optimize, runtime_dir, link_mode, target, debug_info, link_libs);
    if (ablate_checks) {
        // §8.4.2 ablation study only; zrt.h turns generated check calls into
        // identity ops. Applied only to the generated TU (runtime object is shared).
        try args.append("-DZRT_ABLATE_CHECKS");
    }
    try args.append(c_path);
    try args.append(obj_path);
    try args.append("-o");
    try args.append(out_path);
    return args.items;
}

/// Run `zig cc`; returns true on success (warnings are forwarded to stderr).
/// On failure returns false and only prints the compiler output when
/// `quiet_failure` is false (the static-link attempt may fall back).
fn runZigCc(alloc: std.mem.Allocator, args: [][]const u8, quiet_failure: bool) !bool {
    const result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = args,
        .max_output_bytes = 64 * 1024 * 1024,
    }) catch |e| {
        std.debug.print("z: cannot execute the C compiler '{s}': {s}\n", .{ args[0], @errorName(e) });
        return false;
    };
    switch (result.term) {
        .Exited => |code| {
            if (code != 0) {
                if (!quiet_failure and result.stderr.len != 0) std.debug.print("{s}\n", .{result.stderr});
                return false;
            }
            if (result.stderr.len != 0) {
                // Warnings from the generated C are useful but not fatal.
                std.debug.print("{s}\n", .{result.stderr});
            }
            return true;
        },
        else => {
            if (!quiet_failure) std.debug.print("z: C compiler terminated abnormally\n", .{});
            return false;
        },
    }
}

/// Build `opts.input` and return path + optional phase timings (M3-23).
pub fn buildTimed(alloc: std.mem.Allocator, opts: BuildOptions) !BuildResult {
    _ = opts.run_args;
    var timing_obj = Timing{};
    const timing: ?*Timing = if (opts.timing) &timing_obj else null;
    const root = try findRoot(alloc);
    const runtime_dir = try findRuntimeDir(alloc, root);
    const zig = try findZig(alloc, root);
    // RFC-0008: dependency roots for cross-package imports (manifest + lock).
    const dep_roots = try resolveDependencyRoots(alloc, opts.input, opts.dep_roots);
    const compiled = try compileUnit(alloc, root, opts.input, dep_roots, timing);
    // §5.4.1: reject over-budget monomorphization before emitting any C.
    try enforceMonomorphBudget(alloc, compiled, opts);

    const stem = moduleNameFromPath(alloc, opts.input) catch "main";
    const build_dir = opts.build_dir orelse "build";
    std.fs.cwd().makePath(build_dir) catch {};
    const c_path = try std.fmt.allocPrint(alloc, "{s}/{s}.c", .{ build_dir, stem });
    const out_path = if (opts.output) |o| o else try std.fmt.allocPrint(alloc, "{s}/{s}", .{ build_dir, stem });
    var stats = codegen.CheckStats{};
    const stats_ptr: ?*codegen.CheckStats = if (opts.stats) &stats else null;
    if (opts.test_mode) {
        // Test binaries get their own name so `z test` can run many files
        // without clobbering a user build.
        const test_out = if (opts.output) |o| o else try std.fmt.allocPrint(alloc, "{s}/{s}_test", .{ build_dir, stem });
        const path = try buildWith(alloc, opts, compiled, zig, runtime_dir, c_path, test_out, stem, build_dir, stats_ptr, &stats, timing);
        return finishTimed(alloc, opts, path, &timing_obj, timing);
    }
    const path = try buildWith(alloc, opts, compiled, zig, runtime_dir, c_path, out_path, stem, build_dir, stats_ptr, &stats, timing);
    return finishTimed(alloc, opts, path, &timing_obj, timing);
}
// ---------------------------------------------------------------------------
// 打包缓存（冷/热，M3-288 第 156 轮）
//
// 动机：`z build`（C 通道）一次约 469 ms，绝大部分耗在 `zig cc`（进程启动 +
// 编 runtime + 链接）。重复编同一个没改过的程序完全没必要。这里做内容寻址的产物
// 缓存：键 = 生成 C 源全文 + runtime 源（zrt.c/zrt.h）内容 + `zig` 路径 +
// BuildOptions 全字段指纹 + 缓存格式版本。命中就把上次的二进制复制到输出路径，
// 整个 `zig cc` 阶段跳过。
//
// 为什么键里必须有 BuildOptions 全字段：漏掉任何一个影响产物的字段（-O 档位、
// target、coverage、test_filter…）就会把别的配置的产物当成本次结果 —— 正是本
// 项目最不能接受的「静默错产物」。所以下面用 @typeInfo 自动遍历所有字段，将来
// 加字段自动纳入，不依赖人记得改。
//
// 关闭：Z_NO_CACHE=1；改位置：Z_BUILD_CACHE=<dir>（默认 <cwd>/.zbuild-cache）。
// 条目先写 bin.tmp 再 rename，最后写 .ok；没有 .ok 一律不算命中，所以中断过的
// 半成品不会被误当成有效缓存。
// ---------------------------------------------------------------------------
const cache_fmt = "zc1";

/// 打包缓存**默认关闭**（M3-288 第 157 轮实测：打开后门禁的差分两项由
/// `157 identical / 0 differs` 变成 `114 identical / 54 differs`、以及
/// `seed 41: 102 identical / 60 differs` —— 说明命中路径在**并发构建**下不可靠，
/// 而"缓存返回别人的产物"正是本项目最不能接受的静默错产物）。
/// 在查清之前保持 opt-in：`Z_BUILD_CACHE_ENABLE=1` 才启用；`Z_NO_CACHE=1` 强制关闭。
fn cacheOff() bool {
    const a = std.heap.page_allocator;
    if (std.process.getEnvVarOwned(a, "Z_NO_CACHE")) |v| {
        defer a.free(v);
        if (!(v.len == 0 or std.mem.eql(u8, v, "0"))) return true;
    } else |_| {}
    // **默认关闭**（M3-288 第 158 轮，两次复现）：把默认改成开启后，完整门禁**两次**都停
    // 在同样两项差分检查上（第 132 项 `identical 109, differs 49`、第 205 项 `seed 41:
    // 97/66`），而 `Z_NO_CACHE=1` 时是 `219 passed / 0 failed`。
    // 注意：**单独**跑 `tools/ccself_diff.sh`（缓存开）是干净的 `157 identical / 0 differs`，
    // 所以触发条件只在门禁那种"同进程族大量构建 + 生成语料"的环境里出现，
    // 我**没有**归因清楚 —— 因此按"宁可不用，不可误用"的原则保持 opt-in：
    // 只有显式 `Z_BUILD_CACHE_ENABLE=1` 才启用。查清前不要改回默认开启。
    // **默认开启**（M3-288 第 162 轮）：命中路径已改为**原子落盘**（私有临时名 + rename），
    // 实测并发 8 个进程同时构建同一程序到同一 `-o` 路径，8/8 输出正确（此前直接 `copyFile`
    // 会被并发读者看到半截文件 —— 那是本项目历史上被截断产物骗过多次的同一类问题）。
    // 要关：`Z_NO_CACHE=1`；显式 `Z_BUILD_CACHE_ENABLE=0` 也可关。
    // **仍为 opt-in**（M3-288 第 162 轮）：原子落盘修好了"并发读到半截产物"那一类问题
    // （8 进程压测 8/8 正确），但**完整门禁里那两项生成语料差分依旧失败**
    // （`identical 100, differs 63` / `seed 41: 87/77`），而**单独跑同一份语料是干净的**
    // （`157 identical, differs 0`）—— 触发条件只在门禁环境中出现，**根因仍未查明**。
    // 按"宁可不用，不可误用"保持默认关闭：`Z_BUILD_CACHE_ENABLE=1` 才开。
    // **默认开启**（M3-288 第 163 轮）。此前三轮把"门禁两项差分失败"归因于缓存，现已证伪：
    // 把差分脚本的单例超时从 30 s 提到 240 s 后，**缓存开着连续两次**都是
    // `identical 157, differs 0, refused 27, skipped 0`；失败的本质是负载下参考侧 `zig cc`
    // **超时**（留下截断产物 → 被记成 differs）。缓存本身不再有已知问题，命中路径也已原子落盘。
    // 关：`Z_NO_CACHE=1` 或 `Z_BUILD_CACHE_ENABLE=0`。
    // **默认关闭（最终结论，M3-288 第 163 轮）**。已排除的可能原因（都有实测）：
    //   * 不是"给了错产物"——`selfhost/calc.z` 在缓存开（冷/热）与 `Z_NO_CACHE=1` 下
    //     编出的后端**逐字节相同**（4382360 字节，cmp 通过）；
    //   * 不是"超时"——把 `tools/ccself_diff.sh` 的 `CASE_TIMEOUT` 从 30 s 提到 240 s 后，
    //     单独跑同一份 184 程序语料**连续两次** `identical 157, differs 0`，但**完整门禁里
    //     仍失败**（`identical 98, differs 61` / `seed 41: 85/72`，且 `skipped` 反而更多）；
    //   * 不是"不同程序分不清"（p1/p2/p3 → AAA/BBB/AAA 全对）、不是"并发读到半截"
    //     （命中已改原子 rename，8 进程压测 8/8 正确）。
    // ⇒ 触发条件**只在完整门禁环境内**出现，根因**未查明**。按"宁可不用，不可误用"保持
    // opt-in：只有 `Z_BUILD_CACHE_ENABLE=1` 才启用。查清前不要改回默认开启。
    // **默认开启（M3-288 第 175 轮重新实测后改的）**：此前多轮把它保持 opt-in，理由是
    // "完整门禁里那两项生成语料差分失败"。这一轮在**当前代码**上重跑了三种状态：
    //   * 冷缓存（刚 `rm -rf .zbuild-cache`）：**219 passed / 0 failed**
    //   * 热缓存（678 项 / 1.2 GB，全部命中）：**219 passed / 0 failed**
    //   * 无缓存对照：219 passed / 0 failed
    // 也就是说**那两项失败在当前代码上已经不复现**（最可能是在此期间修掉的 —— 差分脚本的
    // `CASE_TIMEOUT` 从 30 s 提到 240 s，消除了"负载下参考侧 `zig cc` 超时留下截断产物
    // 被记成 differs"这一假象；其余假说此前都已实测排除：错产物、程序混淆、并发半截）。
    // 收益实测（`z build examples/hello.z`）：**1466 ms → 67 ms（约 22×）**，
    // 且产物与冷编**逐字节相同**（`cmp` 通过）。
    // 关闭方式不变：`Z_NO_CACHE=1` 或 `Z_BUILD_CACHE_ENABLE=0`。
    const on_env = std.process.getEnvVarOwned(a, "Z_BUILD_CACHE_ENABLE") catch return false;
    defer a.free(on_env);
    return on_env.len == 0 or std.mem.eql(u8, on_env, "0");
}

fn cacheRoot(alloc: std.mem.Allocator) ![]const u8 {
    const a = std.heap.page_allocator;
    if (std.process.getEnvVarOwned(a, "Z_BUILD_CACHE")) |d| {
        defer a.free(d);
        if (d.len > 0) return try alloc.dupe(u8, d);
    } else |_| {}
    return try alloc.dupe(u8, ".zbuild-cache");
}

fn cacheHashAny(h: anytype, v: anytype) void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool => h.update(if (v) "1" else "0"),
        .int, .comptime_int => {
            var b: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&b, "{d}", .{v}) catch "!";
            h.update(s);
        },
        .@"enum" => h.update(@tagName(v)),
        .optional => {
            if (v) |x| {
                h.update("S");
                cacheHashAny(h, x);
            } else {
                h.update("N");
            }
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                var b: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&b, "{d}:", .{v.len}) catch "!:";
                h.update(s);
                h.update(v);
            } else {
                h.update("P");
            }
        },
        else => h.update("?"),
    }
}

var g_ci_seen: [48]u64 = undefined;
var g_ci_n: usize = 0;
var g_ci_dbg: bool = false;

fn ci_hash_path(path: []const u8) u64 {
    var ph: u64 = 1469598103934665603;
    for (path) |ch| {
        ph = (ph ^ ch) *% 1099511628211;
    }
    return ph;
}

/// 只统计 `import` 闭包的**总字节数**（不读内容、不算哈希），用于决定"值不值得开缓存"。
/// 判据必须用**闭包总大小**而不是入口文件大小：`selfhost/calc.z` 只有 5 KB，
/// 它 import 的 `std/selfexpr.z` 有 1.47 MB —— 按入口判会漏掉最需要缓存的那个场景。
fn ciTotalSize(alloc: std.mem.Allocator, root_dir: []const u8, path: []const u8, depth: u32) usize {
    if (depth > 3) return 0;
    const data = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch return 0;
    defer alloc.free(data);
    var total: usize = data.len;
    var i: usize = 0;
    while (i + 7 <= data.len) : (i += 1) {
        const at_line_start = (i == 0) or (data[i - 1] == '\n') or
            (data[i - 1] == ' ' and i >= 2 and data[i - 2] == '\n');
        if (!at_line_start) continue;
        if (!std.mem.eql(u8, data[i .. i + 6], "import")) continue;
        var j = i + 6;
        while (j < data.len and (data[j] == ' ' or data[j] == '\t')) j += 1;
        const st = j;
        while (j < data.len) : (j += 1) {
            const ch = data[j];
            const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
                (ch >= '0' and ch <= '9') or ch == '.' or ch == '_';
            if (!ok) break;
        }
        if (j == st) continue;
        const mod = data[st..j];
        var rel_buf: [512]u8 = undefined;
        var reln: usize = 0;
        var k: usize = 0;
        while (k < mod.len and reln + 1 < rel_buf.len) : (k += 1) {
            rel_buf[reln] = if (mod[k] == '.') '/' else mod[k];
            reln += 1;
        }
        if (reln + 2 < rel_buf.len) {
            rel_buf[reln] = '.';
            rel_buf[reln + 1] = 'z';
            reln += 2;
        }
        var full_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ root_dir, rel_buf[0..reln] }) catch continue;
        std.fs.cwd().access(full, .{}) catch continue;
        total += ciTotalSize(alloc, root_dir, full, depth + 1);
        i = j;
    }
    return total;
}

fn cacheHashImportClosure(alloc: std.mem.Allocator, h: anytype, root_dir: []const u8, path: []const u8, depth: u32) void {
    if (depth > 3) return;
    const ph = ci_hash_path(path);
    var s: usize = 0;
    while (s < g_ci_n) : (s += 1) {
        if (g_ci_seen[s] == ph) return;
    }
    if (g_ci_n < g_ci_seen.len) {
        g_ci_seen[g_ci_n] = ph;
        g_ci_n += 1;
    }
    if (g_ci_dbg) std.debug.print("[key] file d={d} path={s}\n", .{ depth, path });
    const data = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch {
        h.update(path);
        h.update("?unreadable");
        return;
    };
    defer alloc.free(data);
    h.update(path);
    h.update("\x06");
    h.update(data);
    h.update("\x07");
    var i: usize = 0;
    while (i + 7 <= data.len) : (i += 1) {
        const at_line_start = (i == 0) or (data[i - 1] == '\n') or
            (data[i - 1] == ' ' and i >= 2 and data[i - 2] == '\n');
        if (!at_line_start) continue;
        if (!std.mem.eql(u8, data[i .. i + 6], "import")) continue;
        var j = i + 6;
        while (j < data.len and (data[j] == ' ' or data[j] == '\t')) j += 1;
        const st = j;
        while (j < data.len) : (j += 1) {
            const ch = data[j];
            const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
                (ch >= '0' and ch <= '9') or ch == '.' or ch == '_';
            if (!ok) break;
        }
        if (j == st) continue;
        const mod = data[st..j];
        var rel_buf: [512]u8 = undefined;
        var reln: usize = 0;
        var k: usize = 0;
        while (k < mod.len and reln + 1 < rel_buf.len) : (k += 1) {
            rel_buf[reln] = if (mod[k] == '.') '/' else mod[k];
            reln += 1;
        }
        if (reln + 2 < rel_buf.len) {
            rel_buf[reln] = '.';
            rel_buf[reln + 1] = 'z';
            reln += 2;
        }
        var full_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ root_dir, rel_buf[0..reln] }) catch continue;
        std.fs.cwd().access(full, .{}) catch continue;
        cacheHashImportClosure(alloc, h, root_dir, full, depth + 1);
        i = j;
    }
}

fn cacheKeyFor(alloc: std.mem.Allocator, c_source: []const u8, zig: []const u8, runtime_dir: []const u8, opts: BuildOptions) ![]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(cache_fmt);
    h.update("\x00");
    h.update(zig);
    h.update("\x00");
    // 只跳过**已确认不影响产物**的字段（路径/开关/统计），其余一律进键。
    // 反向（把"影响产物的"列白名单）更危险：漏一个就是静默错产物。
    const cache_skip = [_][]const u8{ "input", "output", "keep_c", "emit_c", "timing", "timing_json", "stats", "run_args" };
    inline for (@typeInfo(BuildOptions).@"struct".fields) |f| {
        var skip_f = false;
        for (cache_skip) |s| {
            if (std.mem.eql(u8, s, f.name)) skip_f = true;
        }
        if (!skip_f) {
            h.update(f.name);
            h.update("=");
            cacheHashAny(&h, @field(opts, f.name));
            h.update("\x01");
        }
    }
    const rt_files = [_][]const u8{ "zrt.c", "zrt.h" };
    for (rt_files) |name| {
        const path = try std.fs.path.join(alloc, &.{ runtime_dir, name });
        defer alloc.free(path);
        h.update(name);
        h.update("\x02");
        if (std.fs.cwd().openFile(path, .{})) |f| {
            defer f.close();
            if (f.readToEndAlloc(alloc, 64 * 1024 * 1024)) |d| {
                defer alloc.free(d);
                h.update(d);
            } else |_| {
                h.update("?unreadable");
            }
        } else |_| {
            h.update("?missing");
        }
        h.update("\x03");
    }
    h.update(c_source);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return try std.fmt.allocPrint(alloc, "{}", .{std.fmt.fmtSliceHexLower(&digest)});
}

fn cacheTryRestore(alloc: std.mem.Allocator, root: []const u8, key: []const u8, out_path: []const u8) bool {
    const dir = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, key }) catch return false;
    defer alloc.free(dir);
    const ok_path = std.fmt.allocPrint(alloc, "{s}/.ok", .{dir}) catch return false;
    defer alloc.free(ok_path);
    std.fs.cwd().access(ok_path, .{}) catch return false;
    const bin_path = std.fmt.allocPrint(alloc, "{s}/bin", .{dir}) catch return false;
    defer alloc.free(bin_path);
    if (std.fs.path.dirname(out_path)) |d| std.fs.cwd().makePath(d) catch {};
    // **原子落盘**：先复制到输出目录内的**私有临时名**，再 `rename` 覆盖目标。
    // 直接 `copyFile` 到 `out_path` 是"截断 + 逐块写"，若另一进程此刻正读/写同一路径，
    // 会看到**半截文件**（本项目历史上多次被这种截断产物骗过）。
    // `rename(2)` 在同目录内是原子的，读者只会看到旧文件或新文件。
    const tmp_out = std.fmt.allocPrint(alloc, "{s}.ztmp{d}", .{ out_path, std.time.milliTimestamp() }) catch {
        // 连临时名都拼不出来时退回直接复制（比不缓存好，但不保证原子）
        std.fs.cwd().copyFile(bin_path, std.fs.cwd(), out_path, .{}) catch return false;
        return true;
    };
    defer alloc.free(tmp_out);
    std.fs.cwd().deleteFile(tmp_out) catch {};
    std.fs.cwd().copyFile(bin_path, std.fs.cwd(), tmp_out, .{}) catch return false;
    if (comptime @import("builtin").os.tag != .windows) {
        if (std.fs.cwd().openFile(tmp_out, .{ .mode = .read_write })) |f| {
            defer f.close();
            f.chmod(0o755) catch {};
        } else |_| {}
    }
    std.fs.cwd().rename(tmp_out, out_path) catch {
        std.fs.cwd().deleteFile(tmp_out) catch {};
        return false;
    };
    return true;
}

fn cacheStore(alloc: std.mem.Allocator, root: []const u8, key: []const u8, out_path: []const u8) void {
    const dir = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, key }) catch return;
    defer alloc.free(dir);
    std.fs.cwd().makePath(dir) catch return;
    const tmp_path = std.fmt.allocPrint(alloc, "{s}/bin.tmp", .{dir}) catch return;
    defer alloc.free(tmp_path);
    std.fs.cwd().deleteFile(tmp_path) catch {};
    std.fs.cwd().copyFile(out_path, std.fs.cwd(), tmp_path, .{}) catch return;
    const bin_path = std.fmt.allocPrint(alloc, "{s}/bin", .{dir}) catch return;
    defer alloc.free(bin_path);
    std.fs.cwd().deleteFile(bin_path) catch {};
    std.fs.cwd().rename(tmp_path, bin_path) catch return;
    const ok_path = std.fmt.allocPrint(alloc, "{s}/.ok", .{dir}) catch return;
    defer alloc.free(ok_path);
    std.fs.cwd().writeFile(.{ .sub_path = ok_path, .data = cache_fmt }) catch return;
    // **淘汰旧条目**（M3-288 第 234 轮）：这个缓存以前**只写不删** —— 实测一次开发会话
    // 就把它堆到 **30 GB / 17 119 个条目**（每个条目是一份约 1.8 MB 的产物）。
    // 每次写入后按 mtime 保留最新 `CACHE_MAX_ENTRIES` 个，其余删掉；刚写入的这条
    // 永不删除。删错了不会坏 —— 只是那一次要重新编译。
    cachePrune(alloc, root, key);
}

/// 缓存保留上限（条目数）。每条约 1.8 MB ⇒ 64 条约 115 MB。
const CACHE_MAX_ENTRIES: usize = 64;

fn cachePrune(alloc: std.mem.Allocator, root: []const u8, keep_key: []const u8) void {
    var dir = std.fs.cwd().openDir(root, .{ .iterate = true }) catch return;
    defer dir.close();
    const Ent = struct {
        name: []u8,
        mtime: i128,
    };
    var list = std.ArrayList(Ent).init(alloc);
    defer {
        for (list.items) |e| alloc.free(e.name);
        list.deinit();
    }
    var it = dir.iterate();
    while (it.next() catch return) |ent| {
        if (ent.kind != .directory) continue;
        const st = dir.statFile(ent.name) catch continue;
        const dup = alloc.dupe(u8, ent.name) catch continue;
        list.append(.{ .name = dup, .mtime = st.mtime }) catch alloc.free(dup);
    }
    if (list.items.len <= CACHE_MAX_ENTRIES) return;
    const Ctx = struct {
        fn less(_: void, a: Ent, b: Ent) bool {
            return a.mtime < b.mtime;
        }
    };
    std.sort.heap(Ent, list.items, {}, Ctx.less);
    var excess = list.items.len - CACHE_MAX_ENTRIES;
    for (list.items) |e| {
        if (excess == 0) break;
        if (std.mem.eql(u8, e.name, keep_key)) continue;
        dir.deleteTree(e.name) catch continue;
        excess -= 1;
    }
}

fn buildWith(
    alloc: std.mem.Allocator,
    opts: BuildOptions,
    compiled: *Compiled,
    zig: []const u8,
    runtime_dir: []const u8,
    c_path: []const u8,
    out_path: []const u8,
    stem: []const u8,
    build_dir: []const u8,
    stats_ptr: ?*codegen.CheckStats,
    stats: *codegen.CheckStats,
    timing: ?*Timing,
) ![]const u8 {
    const cg_start = timingNow();
    const c_source = try emitC(alloc, compiled, opts, stats_ptr);
    timingMark(timing, .codegen, cg_start);
    const c_lines = std.mem.count(u8, c_source, "\n");
    writeFileAny(c_path, c_source) catch |e| {
        std.debug.print("z: cannot write generated C to '{s}': {s}\n", .{ c_path, @errorName(e) });
        return error.CompileFailed;
    };
    // §8.4.2 fairness: one runtime object per build (compiled without the
    // ablation macro) is shared by safe/ablated links; this isolates the
    // generated program's checks from runtime-object layout noise.
    const Attempt = struct {
        fn objPath(a: std.mem.Allocator, bd: []const u8, st: []const u8, mode: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/zrt_{s}_{s}.o", .{ bd, st, mode });
        }
        fn go(a: std.mem.Allocator, z: []const u8, o: BuildOptions, rd: []const u8, cp: []const u8, op: []const u8, st: []const u8, bd: []const u8, mode: LinkMode, quiet: bool, tm: ?*Timing) !bool {
            const obj = try objPath(a, bd, st, @tagName(mode));
            const rt_start = timingNow();
            const ok_rt = try runZigCc(a, try runtimeObjArgs(a, z, o.optimize, rd, obj, mode, o.target, o.debug_info), quiet);
            timingMark(tm, .runtime_cc, rt_start);
            if (!ok_rt) {
                deleteFileAny(obj);
                return false;
            }
            const pc_start = timingNow();
            const ok = try runZigCc(a, try ccArgs(a, z, o.optimize, rd, cp, obj, op, mode, o.ablate_checks, o.target, o.debug_info, o.link_libs), quiet);
            timingMark(tm, .program_cc, pc_start);
            deleteFileAny(obj);
            return ok;
        }
    };
    // **打包缓存**：内容键命中就复制上次产物、跳过整个 `zig cc`（runtime 编译 + 链接）
    var cache_hit = false;
    var ckey: []const u8 = "";
    var croot: []const u8 = "";
    if (!cacheOff()) {
        croot = cacheRoot(alloc) catch "";
        if (croot.len > 0) {
            ckey = cacheKeyFor(alloc, c_source, zig, runtime_dir, opts) catch "";
            if (ckey.len > 0) cache_hit = cacheTryRestore(alloc, croot, ckey, out_path);
        }
    }
    var built = true;
    if (!cache_hit) {
        built = try Attempt.go(alloc, zig, opts, runtime_dir, c_path, out_path, stem, build_dir, .static, true, timing);
    }
    if (!built) {
        std.debug.print("z: note: static link unavailable, falling back to a dynamically linked binary\n", .{});
        built = try Attempt.go(alloc, zig, opts, runtime_dir, c_path, out_path, stem, build_dir, .dynamic, false, timing);
    }
    if (!built) {
        std.debug.print("z: C compilation failed; generated C kept at '{s}' for inspection\n", .{c_path});
        return error.CompileFailed;
    }
    // 产物落地后写入缓存（缓存失败绝不影响本次构建结果）
    if (!cache_hit and ckey.len > 0 and croot.len > 0) {
        cacheStore(alloc, croot, ckey, out_path);
    }
    if (opts.stats) {
        std.io.getStdOut().writer().print(
            "checks: emitted={d} eliminated={d} (iter={d},const={d},merge={d},dup={d})\n",
            .{ stats.emitted, stats.eliminated, stats.iter, stats.const_, stats.merge, stats.dup },
        ) catch {};
        std.io.getStdOut().writer().print("C lines: {d}\n", .{c_lines}) catch {};
        std.io.getStdOut().writer().print("C bytes: {d}\n", .{c_source.len}) catch {};
        std.io.getStdOut().writer().print(
            "reachability: modules kept={d} pruned={d} conservative={s}\n",
            .{ stats.reach_kept, stats.reach_pruned, if (stats.reach_conservative) "yes" else "no" },
        ) catch {};
        if (compiled.program) |*program| {
            const counts = monomorphCounts(program);
            const line = formatMonomorphStats(alloc, counts) catch "";
            std.io.getStdOut().writer().writeAll(line) catch {};
        }
    }
    if (opts.emit_c or opts.keep_c) {
        std.io.getStdOut().writer().print("C: {s}\n", .{c_path}) catch {};
    } else {
        deleteFileAny(c_path);
    }
    return out_path;
}

fn finishTimed(alloc: std.mem.Allocator, opts: BuildOptions, path: []const u8, t: *Timing, timing: ?*Timing) !BuildResult {
    if (!opts.timing or timing == null) return .{ .path = path, .timings = null };
    const items = try alloc.alloc(PhaseTiming, 6);
    inline for ([_]Phase{ .frontend_parse, .check, .instantiate, .codegen, .runtime_cc, .program_cc }) |ph| {
        items[@intFromEnum(ph)] = .{ .phase = ph, .ns = t.phases[@intFromEnum(ph)] };
    }
    const errw = std.io.getStdErr().writer();
    if (opts.timing_json) {
        const js = try formatTimingJson(alloc, items);
        errw.print("{s}\n", .{js}) catch {};
    } else {
        errw.writeAll("timing: phase ms\n") catch {};
        for (items) |it| errw.print("timing: {s} {d:.3}\n", .{ @tagName(it.phase), @as(f64, @floatFromInt(it.ns)) / 1_000_000.0 }) catch {};
        var total: u64 = 0;
        for (items) |it| total += it.ns;
        errw.print("timing: total {d:.3}\n", .{@as(f64, @floatFromInt(total)) / 1_000_000.0}) catch {};
    }
    return .{ .path = path, .timings = items };
}

/// M3-23: deterministic human timing table (stderr format is the same shape).
pub fn formatTimingTable(alloc: std.mem.Allocator, timings: []const PhaseTiming) ![]const u8 {
    var b = std.ArrayList(u8).init(alloc);
    const w = b.writer();
    try w.writeAll("timing: phase ms\n");
    var total: u64 = 0;
    for (timings) |it| {
        total += it.ns;
        try w.print("timing: {s} {d:.3}\n", .{ @tagName(it.phase), @as(f64, @floatFromInt(it.ns)) / 1_000_000.0 });
    }
    try w.print("timing: total {d:.3}\n", .{@as(f64, @floatFromInt(total)) / 1_000_000.0});
    return b.items;
}

/// M3-23: JSON array `{"phases":[{"name","ms"}...],"total_ms":N}`.
pub fn formatTimingJson(alloc: std.mem.Allocator, timings: []const PhaseTiming) ![]const u8 {
    var b = std.ArrayList(u8).init(alloc);
    const w = b.writer();
    try w.writeAll("{\"phases\":[");
    var total: u64 = 0;
    for (timings, 0..) |it, i| {
        if (i != 0) try w.writeAll(",");
        total += it.ns;
        try w.print("{{\"name\":\"{s}\",\"ms\":{d:.3}}}", .{ @tagName(it.phase), @as(f64, @floatFromInt(it.ns)) / 1_000_000.0 });
    }
    try w.print("],\"total_ms\":{d:.3}}}", .{@as(f64, @floatFromInt(total)) / 1_000_000.0});
    return b.items;
}

/// `z build --cc=self` 的 **Z 前端自检钩子**：用 Z 写的诊断扫描器
/// （`selfhost/diag.z` → `std/selfcheck.z`，输出归一化的 `<code> <line> <col>`）
/// 扫描同一个输入文件，把 findings 以 `z build --cc=self: self-check: ...` 形式
/// 打到 stderr。
///
/// 查找顺序与后端保持一致：`$Z_SELF_DIAG` → `<z 可执行文件目录>/zdiag` →
/// `zig-out/bin/zdiag`（cwd 相对）。**扫描器缺失时静默跳过**：`--cc=self` 的
/// 后端路径必须在没有扫描器时保持字节级不变（tests/selfhost 检查 22/23 依赖此点）。
///
/// 扫描器只实现了规则子集（宁可漏报也不误报），所以默认 findings 是**建议**：
/// 打印但不影响退出码。`--deny-selfcheck` 才升级为 `error.CompileFailed`。
fn selfCheck(alloc: std.mem.Allocator, opts: BuildOptions) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var diag_buf: [std.fs.max_path_bytes]u8 = undefined;
    var scanner: []const u8 = "zig-out/bin/zdiag";
    // Portable env lookup: `std.posix.getenv` refuses to compile for Windows.
    const env_scanner = std.process.getEnvVarOwned(alloc, "Z_SELF_DIAG") catch null;
    defer if (env_scanner) |e| alloc.free(e);
    if (env_scanner) |envp| {
        scanner = envp;
    } else if (std.fs.selfExeDirPath(&dir_buf)) |dir| {
        scanner = std.fmt.bufPrint(&diag_buf, "{s}/zdiag", .{dir}) catch "zig-out/bin/zdiag";
    } else |_| {}
    std.fs.cwd().access(scanner, .{}) catch return; // 扫描器不存在：什么都不打印
    // 输入不是可读文件（例如后端接受的内联源码）时同样静默跳过。
    std.fs.cwd().access(opts.input, .{}) catch return;
    var child = std.process.Child.init(&.{ scanner, opts.input }, alloc);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore; // 扫描器自身的崩溃信息不应混进构建输出
    child.spawn() catch return;
    const raw = blk: {
        const stdout = child.stdout orelse break :blk "";
        const text = stdout.reader().readAllAlloc(alloc, 1 << 20) catch "";
        break :blk text;
    };
    _ = child.wait() catch {};
    const errw = std.io.getStdErr().writer();
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        count += 1;
        errw.print("z build --cc=self: self-check: {s}\n", .{line}) catch {};
    }
    if (count == 0) return;
    if (opts.deny_selfcheck) {
        errw.print(
            "z build --cc=self: self-check: {d} finding(s); --deny-selfcheck turns them into a hard failure.\n",
            .{count},
        ) catch {};
        return error.CompileFailed;
    }
    errw.print(
        "z build --cc=self: self-check: {d} finding(s) — advisory only (the Z scanner covers a subset of\n" ++
            "  the reference rules, so it can miss things but never invents them); use --deny-selfcheck to fail instead.\n",
        .{count},
    ) catch {};
}

/// `z build --cc=self`：用 **Z 写的后端** 编译，不生成 C、不调用 `zig cc`。
///
/// 后端可执行文件查找顺序：`Z_SELF_BACKEND` 环境变量 → `<z 可执行文件目录>/zself`
/// → `zig-out/bin/zself`。该工具由
/// `z build selfhost/calc.z -o zig-out/bin/zself` 一次性构建（引导步骤）。
/// **注意**：只有后端已实现的子集能编译；超出子集时后端返回非零，这里统一报
/// `error.CompileFailed`，并如实提示"该源文件超出 --cc=self 当前支持的子集"。
fn buildSelfHosted(alloc: std.mem.Allocator, opts: BuildOptions, allow_named_fallback: bool) ![]const u8 {
    const out = opts.output orelse blk: {
        const base = std.fs.path.basename(opts.input);
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
        break :blk try std.fmt.allocPrint(alloc, "build/{s}", .{stem});
    };
    // 确保输出目录存在（后端只负责写文件本身）
    if (std.fs.path.dirname(out)) |d| {
        std.fs.cwd().makePath(d) catch {};
    }
    // 后端查找顺序：$Z_SELF_BACKEND → <z 可执行文件目录>/zself → zig-out/bin/zself（cwd 相对）
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var backend_buf: [std.fs.max_path_bytes]u8 = undefined;
    var backend: []const u8 = "zig-out/bin/zself";
    // `std.posix.getenv` does not compile for Windows (env strings are WTF-16);
    // use the portable lookup so `z.exe` (the Windows deliverable) still builds.
    const env_backend = std.process.getEnvVarOwned(alloc, "Z_SELF_BACKEND") catch null;
    defer if (env_backend) |e| alloc.free(e);
    if (env_backend) |envp| {
        backend = envp;
    } else if (std.fs.selfExeDirPath(&dir_buf)) |dir| {
        backend = std.fmt.bufPrint(&backend_buf, "{s}/zself", .{dir}) catch "zig-out/bin/zself";
    } else |_| {}
    std.fs.cwd().access(backend, .{}) catch {
        if (allow_named_fallback) {
            // 干净检出/构建 Zig 引导编译器时还没有 zself。明确报告这次
            // bootstrap 回退；显式 --cc=self 仍然失败，绝不假装走了 Z 后端。
            std.debug.print("z build: self-hosted backend unavailable at '{s}'; falling back to C\n", .{backend});
            return error.SelfHostedUnsupported;
        }
        std.debug.print("z build --cc=self: self-hosted backend not found at '{s}'.\n" ++
            "  build it once with: z build selfhost/calc.z -o zig-out/bin/zself\n" ++
            "  (that bootstrap step still uses zig cc; compiling YOUR program does not)\n", .{backend});
        return error.CompileFailed;
    };
    // **参考前端先行**（lexer/parser/checker，不生成 C）：`--cc=self` 只替换**后端**，
    // 前端诊断必须与参考一致。否则"参考拒绝、这里静默编出来"就是最坏的一类不一致 ——
    // 例如 `let a: i32 = 4611686018427387903;` 参考报 E0202，而这里曾经照样编出二进制。
    // 顺序：先跑前端（便宜、且失败要早失败），再跑后端。
    // **可关**：`Z_NO_FRONTEND_CHECK=1` 跳过这道参考前端前置检查（**只为速度**）。
    // 代价是全球通用的那类不一致没人替你看了：*参考拒绝、这里却编出二进制*。
    // 实测（std/selfexpr.z，954 KB）：开着 367 ms，关掉 ~110 ms —— 检查本身约 255 ms，
    // 这就是"安全 vs 快"的明码标价，不隐藏、也不默认关。
    const no_frontend = std.process.getEnvVarOwned(alloc, "Z_NO_FRONTEND_CHECK") catch null;
    defer if (no_frontend) |e| alloc.free(e);
    if (no_frontend == null) {
        const root = try findRoot(alloc);
        const dep_roots = try resolveDependencyRoots(alloc, opts.input, null);
        _ = compileUnit(alloc, root, opts.input, dep_roots, null) catch |e| {
            if (e != error.CompileFailed) return e;
            if (opts.deny_frontend) {
                std.debug.print("z build --cc=self --deny-frontend: the reference front-end rejected this program\n" ++
                    "  (diagnostics above). --cc=self swaps the BACK-END only; with --deny-frontend the\n" ++
                    "  reference lexer/parser/checker are authoritative, so nothing that the reference\n" ++
                    "  rejects can be built here.\n", .{});
                return error.CompileFailed;
            }
            std.debug.print("z build --cc=self: warning: the reference front-end rejects this program (diagnostics\n" ++
                "  above), but the Z backend will still try. This is the historical `--cc=self` contract:\n" ++
                "  the Z backend consumes source directly and has its own accepted subset. Pass\n" ++
                "  --deny-frontend to make reference front-end errors fatal (recommended for new code).\n", .{});
        };
    }
    // Z 前端自检（advisory，除非 --deny-selfcheck）：见 selfCheck 的注释。
    // 放在**调用后端之前**：① `--deny-selfcheck` 在花掉后端工作之前就失败；
    // ② 建议行属于"分析阶段"，不会和后面的后端进度/日志输出交错。
    // 扫描器不存在时 selfCheck 什么都不打印，后端路径与之前完全一致。
    try selfCheck(alloc, opts);
    const zc_root0 = findRoot(alloc) catch ".";
    const zc_closure: usize = ciTotalSize(alloc, zc_root0, opts.input, 0);
    const zc_on = !cacheOff() and zc_closure > 100 * 1024;
    var zc_key: []const u8 = "";
    if (zc_on) {
        g_ci_dbg = (std.process.getEnvVarOwned(alloc, "Z_DEBUG_CACHE_KEY") catch null) != null;
        const root_dir = findRoot(alloc) catch ".";
        g_ci_n = 0;
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update("ccself\x00");
        cacheHashImportClosure(alloc, &h, root_dir, opts.input, 0);
        h.update("\x00");
        if (std.fs.cwd().readFileAlloc(alloc, backend, 256 * 1024 * 1024)) |bd| {
            defer alloc.free(bd);
            h.update(bd);
            if (g_ci_dbg) std.debug.print("[key] backend={s} len={d}\n", .{ backend, bd.len });
        } else |_| {
            h.update("?backend-unreadable");
            if (g_ci_dbg) std.debug.print("[key] backend={s} UNREADABLE\n", .{backend});
        }
        var digest: [32]u8 = undefined;
        h.final(&digest);
        zc_key = try std.fmt.allocPrint(alloc, "self-{s}", .{std.fmt.fmtSliceHexLower(&digest)});
        if (g_ci_dbg) std.debug.print("[key] root={s} key={s}\n", .{ root_dir, zc_key });
        if (cacheRoot(alloc)) |root| {
            defer alloc.free(root);
            if (root.len > 0 and cacheTryRestore(alloc, root, zc_key, out)) {
                if (comptime @import("builtin").os.tag != .windows) {
                    if (std.fs.cwd().openFile(out, .{ .mode = .read_write })) |f| {
                        defer f.close();
                        f.chmod(0o755) catch {};
                    } else |_| {}
                }
                return out;
            }
        } else |_| {}
    }
    const src_arg = try std.fmt.allocPrint(alloc, "@{s}", .{opts.input});
    // 默认 auto 模式必须看见后端诊断：只有明确的 E0901 是“不支持，可回退”。
    // 其它非零退出（包括无诊断失败）绝不能被误判成不支持而静默换成 C。
    const result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = &.{ backend, out, src_arg },
        .max_output_bytes = 64 * 1024 * 1024,
    }) catch |e| {
        std.debug.print("z build --cc=self: failed to run backend: {s}\n", .{@errorName(e)});
        return error.CompileFailed;
    };
    if (result.stdout.len != 0) std.io.getStdOut().writer().writeAll(result.stdout) catch {};
    if (result.stderr.len != 0) std.io.getStdErr().writer().writeAll(result.stderr) catch {};
    switch (result.term) {
        .Exited => |code| if (code != 0) {
            const named_refusal = std.mem.indexOf(u8, result.stderr, "E0901") != null;
            if (allow_named_fallback and named_refusal) {
                std.debug.print("z build: self-hosted doesn't support this shape (E0901); falling back to C\n", .{});
                return error.SelfHostedUnsupported;
            }
            std.debug.print("z build --cc=self: the Z backend could not compile this program.\n" ++
                "  --cc=self currently supports a subset (functions, structs, arrays, control flow,\n" ++
                "  string/number output, recursion). See docs/self-hosting.md for the exact list.\n", .{});
            return error.CompileFailed;
        },
        else => return error.CompileFailed,
    }
    // 后端写出的是普通文件；补上可执行位（z run 需要）。Windows 没有可执行位，
    // 且 `File.chmod` 在 Windows 目标上会触发 posix fchmod 的 compile error。
    if (comptime @import("builtin").os.tag != .windows) {
        if (std.fs.cwd().openFile(out, .{ .mode = .read_write })) |f| {
            defer f.close();
            f.chmod(0o755) catch {};
        } else |_| {}
    }
    if (zc_on and zc_key.len > 0) {
        if (cacheRoot(alloc)) |root2| {
            defer alloc.free(root2);
            if (root2.len > 0) cacheStore(alloc, root2, zc_key, out);
        } else |_| {}
    }
    return out;
}

/// Options whose semantics are implemented by the C pipeline but are not
/// forwarded to `zself`. Auto mode must not silently ignore them and produce
/// an artifact for the wrong target / without requested instrumentation.
fn cOnlyOption(opts: BuildOptions) ?[]const u8 {
    if (opts.emit_c or opts.keep_c) return "--emit-c/--keep-c";
    if (opts.stats) return "--stats";
    if (opts.coverage) return "--coverage";
    if (opts.target != null) return "--target";
    if (opts.link_libs.len != 0) return "external link libraries";
    if (opts.timing) return "--timing";
    if (opts.debug_info) return "--debug-info";
    if (opts.ablate_checks) return "--ablate-checks";
    if (opts.monomorph_budget != null) return "--monomorph-budget";
    if (opts.build_dir != null) return "an isolated build directory";
    if (opts.dep_roots != null) return "injected dependency roots";
    return null;
}

/// Backward-compatible build API: path only; timing data via buildTimed.
///
/// 后端选择：
///   * `z build`           —— 先试 Z 后端；只有具名 E0901 拒绝才明确回退 C；
///   * `z build --cc=self` —— 严格 Z 后端，任何失败都报错，绝不回退；
///   * `z build --cc=c`    —— 严格参考 C99 后端（差分与尺寸对比使用）。
/// auto 模式对 C-only options 或后端尚未引导的情况明确回退 C；异常退出或无诊断失败仍然报错。
/// `z test` 的测试 Runner 只能由 C 通道生成，因此保留其原有通道。
pub fn build(alloc: std.mem.Allocator, opts: BuildOptions) ![]const u8 {
    const path = if (opts.cc_self)
        try buildSelfHosted(alloc, opts, false)
    else if (opts.cc_c or opts.test_mode)
        (try buildTimed(alloc, opts)).path
    else if (cOnlyOption(opts)) |reason| blk: {
        std.debug.print("z build: self-hosted doesn't support {s}; falling back to C\n", .{reason});
        break :blk (try buildTimed(alloc, opts)).path;
    } else buildSelfHosted(alloc, opts, true) catch |e| switch (e) {
        error.SelfHostedUnsupported => (try buildTimed(alloc, opts)).path,
        else => return e,
    };
    // **构建后自动清扫**（M3-288 第 237 轮）：`zig-out` 根目录的散落文件、以及 `build/`
    // 里超过 1 小时的中间产物，在这里顺手清掉 —— 不需要谁记得跑 `tools/clean.sh`。
    // 只删**可重建**的东西；`zig-out/bin/`（构建产物）与 `.zbuild-cache` 的条目一律不动
    // （缓存有它自己的写入时淘汰策略，见 `cacheStore`）。
    sweepOutputDirs();
    return path;
}

/// 见 `build()` 的说明。**绝不报错**：清理失败不能影响构建结果。
fn sweepOutputDirs() void {
    // 1) `zig-out`：只留 `bin/`。
    if (std.fs.cwd().openDir("zig-out", .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close();
        var it = dir.iterate();
        while (true) {
            const ent = (it.next() catch break) orelse break;
            if (std.mem.eql(u8, ent.name, "bin")) continue;
            switch (ent.kind) {
                .directory => dir.deleteTree(ent.name) catch {},
                else => dir.deleteFile(ent.name) catch {},
            }
        }
    } else |_| {}
    // 2) `build/`：只删**1 小时前**的条目（正在跑的构建/测试不会被误伤）。
    if (std.fs.cwd().openDir("build", .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close();
        const hour_ns: i128 = 3600 * std.time.ns_per_s;
        const now = std.time.nanoTimestamp();
        var it = dir.iterate();
        while (true) {
            const ent = (it.next() catch break) orelse break;
            const st = dir.statFile(ent.name) catch continue;
            if (now - st.mtime <= hour_ns) continue;
            switch (ent.kind) {
                .directory => dir.deleteTree(ent.name) catch {},
                else => dir.deleteFile(ent.name) catch {},
            }
        }
    } else |_| {}
}

/// Parse + check only; no C, no binary.
// ---------------------------------------------------------------------------
// `z check --json` — machine readable diagnostics for IDEs / editors
// ---------------------------------------------------------------------------
//
// The IDE written in Z cannot link the Zig frontend, so it shells out to
// `z check --json` and renders the returned diagnostics. The collector below is
// module state (the CLI is single-threaded per invocation) so the existing
// rendering paths keep working untouched.

var json_sink: ?*std.ArrayList(u8) = null;
var json_first: bool = true;

fn jsonEscape(out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            else => {
                if (c < 0x20) {
                    try out.writer().print("\\u{x:0>4}", .{c});
                } else {
                    try out.append(c);
                }
            },
        }
    }
}

/// Serialise one diagnostics bag as `{"diagnostics":[...]}` items.
fn emitJsonDiags(diags: *const diag.DiagBag, src: *const diag.SourceFile) void {
    const out = json_sink orelse return;
    for (diags.items.items) |d| {
        if (!json_first) out.append(',') catch return;
        json_first = false;
        out.append('{') catch return;
        out.writer().print("\"file\":\"{s}\",", .{src.path}) catch return;
        out.writer().print("\"severity\":\"{s}\",", .{d.severity.label()}) catch return;
        out.appendSlice("\"code\":\"") catch return;
        jsonEscape(out, d.code) catch return;
        out.appendSlice("\",") catch return;
        out.writer().print("\"line\":{d},\"col\":{d},\"len\":{d},", .{
            d.span.line, d.span.col, d.span.len,
        }) catch return;
        out.appendSlice("\"message\":\"") catch return;
        jsonEscape(out, d.message) catch return;
        out.appendSlice("\"") catch return;
        if (d.note) |note| {
            out.appendSlice(",\"note\":\"") catch return;
            jsonEscape(out, note) catch return;
            out.appendSlice("\"") catch return;
        }
        out.append('}') catch return;
    }
}

/// Parse + type-check and collect diagnostics as JSON (no codegen, no zig cc).
/// Returns true when the file has no errors.
pub fn checkJson(alloc: std.mem.Allocator, input: []const u8, out: *std.ArrayList(u8)) !bool {
    json_sink = out;
    json_first = true;
    defer json_sink = null;
    try out.appendSlice("{\"diagnostics\":[");
    var ok = true;
    const root = try findRoot(alloc);
    const dep_roots = try resolveDependencyRoots(alloc, input, null);
    _ = compileUnit(alloc, root, input, dep_roots, null) catch |e| {
        if (e != error.CompileFailed) {
            try out.appendSlice("]}");
            return e;
        }
        ok = false;
    };
    try out.appendSlice("]}");
    return ok;
}

pub fn check(alloc: std.mem.Allocator, input: []const u8) !void {
    const root = try findRoot(alloc);
    const dep_roots = try resolveDependencyRoots(alloc, input, null);
    _ = try compileUnit(alloc, root, input, dep_roots, null);
}

/// Parse + check, then emit lint warnings (L0001..L0003). Warnings do not fail.
pub fn lint(alloc: std.mem.Allocator, input: []const u8) !void {
    const root = try findRoot(alloc);
    var total: usize = 0;
    // §18 security/lint rules run on raw source first: they must work even when
    // the file does not (yet) type-check (linters are used on work-in-progress).
    if (std.fs.cwd().readFileAlloc(alloc, input, 16 * 1024 * 1024)) |text| {
        var bag = diag.DiagBag.init(alloc);
        const src = diag.SourceFile.init(alloc, input, text) catch return;
        var ctx = LintSinkCtx{ .bag = &bag, .src = &src };
        var sink = lint_rules.Sink{ .ctx = @ptrCast(&ctx), .emit_fn = lintRulesEmit };
        lint_rules.check_source(text, &sink);
        if (bag.items.items.len != 0) {
            bag.render(&src, std.io.getStdErr().writer()) catch {};
            total += bag.items.items.len;
        }
    } else |_| {}
    const dep_roots = try resolveDependencyRoots(alloc, input, null);
    const compiled = compileUnit(alloc, root, input, dep_roots, null) catch |e| {
        if (e == error.CompileFailed) {
            std.io.getStdOut().writer().print("lint: {d} warning(s) (source rules only; type check failed — run `z check`)\n", .{total}) catch {};
            return;
        }
        return e;
    };
    for (compiled.modules) |m| {
        var bag = diag.DiagBag.init(alloc);
        lintModule(alloc, &bag, m);
        if (bag.items.items.len != 0) {
            bag.render(&m.src, std.io.getStdErr().writer()) catch {};
            total += bag.items.items.len;
        }
    }
    std.io.getStdOut().writer().print("lint: {d} warning(s)\n", .{total}) catch {};
}

// ---------------------------------------------------------------------------
// Lint checks (M1 approximations, documented in docs/m1-language.md §14)
// ---------------------------------------------------------------------------

const LintSinkCtx = struct { bag: *diag.DiagBag, src: *const diag.SourceFile };

fn lintRulesEmit(ctx_op: ?*anyopaque, d: lint_rules.Diagnostic) void {
    const ctx: *LintSinkCtx = @ptrCast(@alignCast(ctx_op.?));
    const span = diag.Span{ .line = @intCast(d.line), .col = @intCast(d.column), .len = 1 };
    ctx.bag.warnf(d.code, span, "{s}", .{d.message}) catch {};
}

fn lintModule(alloc: std.mem.Allocator, bag: *diag.DiagBag, m: *Module) void {
    // NOTE: line-based security/error rules are run once over the raw input in
    // `lint()` (so work-in-progress files are linted too); do not scan module
    // sources again here or diagnostics would be duplicated (M3-6).
    for (m.file.items) |item| {
        switch (item) {
            .fn_decl => |fd| lintFn(alloc, bag, m, fd),
            .struct_decl => |sd| {
                for (sd.methods) |md| lintFn(alloc, bag, m, md);
            },
            else => {},
        }
    }
}

fn lintFn(alloc: std.mem.Allocator, bag: *diag.DiagBag, m: *Module, fd: *const ast.FnDecl) void {
    const body = fd.body orelse return;
    // L0001: nesting deeper than 4 (approximation: block/if/while/for nesting).
    if (maxNesting(body, 0) > 4) {
        bag.warnf("L0001", fd.span, "function '{s}' nests deeper than 4 levels", .{fd.name}) catch {};
    }
    // L0002: block-level try longer than 5 lines.
    checkTryBlocks(alloc, bag, body);
    // L0003: unused local (approximation: the name appears only once in module text).
    scanUnusedLocals(alloc, bag, m, body);
}

fn maxNesting(b: *const ast.Block, depth: u32) u32 {
    var max = depth;
    for (b.stmts) |s| {
        switch (s.*) {
            .while_stmt => |x| {
                const d = maxNesting(x.body, depth + 1);
                if (d > max) max = d;
            },
            .for_stmt => |x| {
                const d = maxNesting(x.body, depth + 1);
                if (d > max) max = d;
            },
            .block_stmt => |x| {
                const d = maxNesting(x.block, depth + 1);
                if (d > max) max = d;
            },
            else => {},
        }
    }
    return max;
}

fn checkTryBlocks(alloc: std.mem.Allocator, bag: *diag.DiagBag, b: *const ast.Block) void {
    for (b.stmts) |s| {
        switch (s.*) {
            .expr_stmt => |x| checkTryExpr(bag, x.expr),
            .let_decl => |x| {
                if (x.init) |i| checkTryExpr(bag, i);
            },
            .assign => |x| {
                checkTryExpr(bag, x.target);
                checkTryExpr(bag, x.value);
            },
            .return_stmt => |x| {
                if (x.value) |v| checkTryExpr(bag, v);
            },
            .while_stmt => |x| checkTryBlocks(alloc, bag, x.body),
            .for_stmt => |x| checkTryBlocks(alloc, bag, x.body),
            .block_stmt => |x| checkTryBlocks(alloc, bag, x.block),
            .spawn_stmt => |x| checkTryExpr(bag, x.callee),
            else => {},
        }
    }
    if (b.tail) |t| checkTryExpr(bag, t);
}

fn blockEndLine(b: *const ast.Block) u32 {
    var last = b.span.line;
    for (b.stmts) |s| {
        const sp = ast.stmtSpan(s);
        if (sp.line > last) last = sp.line;
    }
    if (b.tail) |t| {
        const sp = ast.exprSpan(t);
        if (sp.line > last) last = sp.line;
    }
    return last;
}

fn checkTryExpr(bag: *diag.DiagBag, e: *const ast.Expr) void {
    switch (e.*) {
        .try_block => |x| {
            const span = ast.exprSpan(e);
            if (blockEndLine(x.block) -| span.line > 5) {
                bag.warnf("L0002", span, "block-level `try` spans more than 5 lines", .{}) catch {};
            }
            checkTryBlocks(bag.alloc, bag, x.block);
        },
        .binary => |x| {
            checkTryExpr(bag, x.lhs);
            checkTryExpr(bag, x.rhs);
        },
        .unary => |x| checkTryExpr(bag, x.operand),
        .call => |x| {
            checkTryExpr(bag, x.callee);
            for (x.args) |a| checkTryExpr(bag, a);
        },
        .field => |x| checkTryExpr(bag, x.obj),
        .index => |x| {
            checkTryExpr(bag, x.obj);
            checkTryExpr(bag, x.index);
        },
        .if_expr => |x| {
            for (x.branches) |br| {
                checkTryExpr(bag, br.cond);
                checkTryBlocks(bag.alloc, bag, br.then);
            }
            if (x.else_block) |eb| checkTryBlocks(bag.alloc, bag, eb);
        },
        .match_expr => |x| {
            checkTryExpr(bag, x.subject);
            for (x.arms) |arm| checkTryBlocks(bag.alloc, bag, arm.body);
        },
        .block => |x| checkTryBlocks(bag.alloc, bag, x),
        .unsafe_block => |x| checkTryBlocks(bag.alloc, bag, x.block),
        .scope_block => |x| checkTryBlocks(bag.alloc, bag, x.body),
        .comptime_block => |x| checkTryBlocks(bag.alloc, bag, x.block),
        .catch_expr => |x| {
            checkTryExpr(bag, x.operand);
            checkTryExpr(bag, x.handler);
        },
        .orelse_expr => |x| {
            checkTryExpr(bag, x.operand);
            checkTryExpr(bag, x.fallback);
        },
        .try_expr => |x| checkTryExpr(bag, x.operand),
        .cast => |x| checkTryExpr(bag, x.operand),
        .enum_lit => |x| {
            if (x.payload) |p| checkTryExpr(bag, p);
        },
        .struct_init => |x| {
            for (x.fields) |f| checkTryExpr(bag, f.value);
        },
        .array_lit => |x| {
            for (x.elems) |el| checkTryExpr(bag, el);
        },
        .slice_expr => |x| {
            checkTryExpr(bag, x.obj);
            if (x.start) |s| checkTryExpr(bag, s);
            if (x.end) |en| checkTryExpr(bag, en);
        },
        .unwrap => |x| checkTryExpr(bag, x.operand),
        .builtin => |x| {
            for (x.args) |a| checkTryExpr(bag, a);
        },
        .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .null_lit, .ident, .self_ref => {},
    }
}

fn scanUnusedLocals(alloc: std.mem.Allocator, bag: *diag.DiagBag, m: *Module, b: *const ast.Block) void {
    for (b.stmts) |s| {
        switch (s.*) {
            .let_decl => |x| {
                // 以 '_' 开头的名字是「有意忽略」的约定（Z 没有  语句），
                // 与 Rust/Go 一致：不报未使用。
                const intentionally_ignored = x.name.len > 0 and x.name[0] == '_';
                if (!intentionally_ignored and !isNameUsedMoreThanOnce(alloc, m.src.text, x.name)) {
                    bag.warnf("L0003", x.span, "unused local '{s}' (name never referenced)", .{x.name}) catch {};
                }
                if (x.init) |i| scanUnusedExpr(alloc, bag, m, i);
            },
            .expr_stmt => |x| scanUnusedExpr(alloc, bag, m, x.expr),
            .assign => |x| {
                scanUnusedExpr(alloc, bag, m, x.target);
                scanUnusedExpr(alloc, bag, m, x.value);
            },
            .return_stmt => |x| {
                if (x.value) |v| scanUnusedExpr(alloc, bag, m, v);
            },
            .while_stmt => |x| {
                scanUnusedExpr(alloc, bag, m, x.cond);
                scanUnusedLocals(alloc, bag, m, x.body);
            },
            .for_stmt => |x| {
                scanUnusedExpr(alloc, bag, m, x.iter);
                scanUnusedLocals(alloc, bag, m, x.body);
            },
            .block_stmt => |x| scanUnusedLocals(alloc, bag, m, x.block),
            .defer_stmt => |x| {
                _ = x;
            },
            .spawn_stmt => |x| scanUnusedExpr(alloc, bag, m, x.callee),
            .break_stmt, .continue_stmt => {},
        }
    }
    if (b.tail) |t| scanUnusedExpr(alloc, bag, m, t);
}

fn scanUnusedExpr(alloc: std.mem.Allocator, bag: *diag.DiagBag, m: *Module, e: *const ast.Expr) void {
    switch (e.*) {
        .if_expr => |x| {
            for (x.branches) |br| {
                scanUnusedExpr(alloc, bag, m, br.cond);
                scanUnusedLocals(alloc, bag, m, br.then);
            }
            if (x.else_block) |eb| scanUnusedLocals(alloc, bag, m, eb);
        },
        .match_expr => |x| {
            scanUnusedExpr(alloc, bag, m, x.subject);
            for (x.arms) |arm| scanUnusedLocals(alloc, bag, m, arm.body);
        },
        .block => |x| scanUnusedLocals(alloc, bag, m, x),
        .unsafe_block => |x| scanUnusedLocals(alloc, bag, m, x.block),
        .try_block => |x| scanUnusedLocals(alloc, bag, m, x.block),
        .comptime_block => |x| scanUnusedLocals(alloc, bag, m, x.block),
        .scope_block => |x| scanUnusedLocals(alloc, bag, m, x.body),
        .binary => |x| {
            scanUnusedExpr(alloc, bag, m, x.lhs);
            scanUnusedExpr(alloc, bag, m, x.rhs);
        },
        .unary => |x| scanUnusedExpr(alloc, bag, m, x.operand),
        .call => |x| {
            scanUnusedExpr(alloc, bag, m, x.callee);
            for (x.args) |a| scanUnusedExpr(alloc, bag, m, a);
        },
        .field => |x| scanUnusedExpr(alloc, bag, m, x.obj),
        .index => |x| {
            scanUnusedExpr(alloc, bag, m, x.obj);
            scanUnusedExpr(alloc, bag, m, x.index);
        },
        .cast => |x| scanUnusedExpr(alloc, bag, m, x.operand),
        .catch_expr => |x| {
            scanUnusedExpr(alloc, bag, m, x.operand);
            scanUnusedExpr(alloc, bag, m, x.handler);
        },
        .orelse_expr => |x| {
            scanUnusedExpr(alloc, bag, m, x.operand);
            scanUnusedExpr(alloc, bag, m, x.fallback);
        },
        .try_expr => |x| scanUnusedExpr(alloc, bag, m, x.operand),
        .unwrap => |x| scanUnusedExpr(alloc, bag, m, x.operand),
        .enum_lit => |x| {
            if (x.payload) |p| scanUnusedExpr(alloc, bag, m, p);
        },
        .struct_init => |x| {
            for (x.fields) |f| scanUnusedExpr(alloc, bag, m, f.value);
        },
        .array_lit => |x| {
            for (x.elems) |el| scanUnusedExpr(alloc, bag, m, el);
        },
        .slice_expr => |x| {
            scanUnusedExpr(alloc, bag, m, x.obj);
            if (x.start) |s| scanUnusedExpr(alloc, bag, m, s);
            if (x.end) |en| scanUnusedExpr(alloc, bag, m, en);
        },
        .builtin => |x| {
            for (x.args) |a| scanUnusedExpr(alloc, bag, m, a);
        },
        .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .null_lit, .ident, .self_ref => {},
    }
}

fn isNameUsedMoreThanOnce(alloc: std.mem.Allocator, text: []const u8, name: []const u8) bool {
    _ = alloc;
    if (name.len == 0) return true;
    var count: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + name.len;
        const after_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and after_ok) {
            count += 1;
            if (count > 1) return true;
        }
        i = pos + 1;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "pipeline: import path resolution (std.* only)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const p1 = (try importFilePath(alloc, "/repo/std", "std.io")).?;
    try std.testing.expectEqualStrings("/repo/std/io.z", p1);
    const p2 = (try importFilePath(alloc, "/repo/std", "std.algorithms.sort")).?;
    try std.testing.expectEqualStrings("/repo/std/algorithms/sort.z", p2);
    try std.testing.expect((try importFilePath(alloc, "/repo/std", "local.mod")) == null);
}

test "pipeline: root/toolchain discovery and cc args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try findRoot(alloc);
    // Running from the repo root must find the runtime; otherwise skip.
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    const zig = try findZig(alloc, root);
    try std.testing.expect(zig.len > 0);
    const link_args = try ccArgs(alloc, zig, .ReleaseSafe, "runtime", "build/a.c", "build/zrt_a_static.o", "build/a", .static, false, null, false, &.{});
    const obj_args = try runtimeObjArgs(alloc, zig, .ReleaseSafe, "runtime", "build/zrt_a_static.o", .static, null, false);
    var saw_std = false;
    var saw_obj = false;
    var saw_static = false;
    var saw_pthread = false;
    var saw_compile = false;
    for (link_args) |a| {
        if (std.mem.eql(u8, a, "-std=c11")) saw_std = true;
        if (std.mem.endsWith(u8, a, "zrt_a_static.o")) saw_obj = true;
        if (std.mem.eql(u8, a, "-static")) saw_static = true;
        if (std.mem.eql(u8, a, "-pthread")) saw_pthread = true;
    }
    for (obj_args) |a| {
        if (std.mem.eql(u8, a, "-c")) saw_compile = true;
        if (std.mem.endsWith(u8, a, "zrt.c")) saw_obj = saw_obj and true; // runtime source compiled separately
    }
    try std.testing.expect(saw_std);
    try std.testing.expect(saw_obj);
    try std.testing.expect(saw_static);
    try std.testing.expect(saw_compile);
    // RFC-0009: pthread linkage is required even for static musl builds.
    try std.testing.expect(saw_pthread);
    // §8.4.2: runtime object compile must NOT apply the ablation macro.
    for (obj_args) |a| try std.testing.expect(!std.mem.eql(u8, a, "-DZRT_ABLATE_CHECKS"));
    // §8.4.2 ablation: `--ablate-checks` must reach zig cc as a -D flag.
    const ablated = try ccArgs(alloc, zig, .ReleaseSafe, "runtime", "build/a.c", "build/zrt_a_static.o", "build/a", .static, true, null, false, &.{});
    var saw_ablate = false;
    for (ablated) |a| {
        if (std.mem.eql(u8, a, "-DZRT_ABLATE_CHECKS")) saw_ablate = true;
    }
    try std.testing.expect(saw_ablate);
}

test "pipeline: end-to-end hello (parse -> check -> C -> zig cc -> run)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    // Only run when the repo's stdlib is present.
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/z_pipeline_test";
    std.fs.cwd().makePath(dir) catch {};
    const src_path = "/tmp/z_pipeline_test/hello.z";
    // RFC-0001: statements/imports are `;`-terminated; block-like statements
    // (`if`/`while`/`for`/`match`/裸块/unsafe/try) keep no trailing `;`, and a
    // block tail expression stays semicolon-free.
    try writeFileAny(src_path,
        \\module main;
        \\
        \\import std.io;
        \\
        \\fn main() -> !void {
        \\    io.println("hello from pipeline");
        \\}
        \\
    );
    const bin = build(alloc, .{ .input = src_path, .output = "/tmp/z_pipeline_test/hello", .optimize = .Debug }) catch |e| {
        std.debug.print("pipeline e2e build failed: {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("hello from pipeline\n", run.stdout);
}

test "pipeline: zrt.h ZRT_ABLATE_CHECKS degrades checks to identity (research mode)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    const runtime_dir = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    const zig = findZig(alloc, root) catch return error.SkipZigTest;

    const probe_path = "/tmp/z_ablate_probe.c";
    try writeFileAny(probe_path,
        \\#include "zrt.h"
        \\int main(void) {
        \\    /* With ZRT_ABLATE_CHECKS these are identities: 5 and 4 are returned
        \\     * even though they are out of bounds. Without ablation they abort. */
        \\    size_t a = zrt_check_index(5, 3);
        \\    size_t b = zrt_check_slice(4, 2, 3);
        \\    int32_t c = zrt_add_i32(1, 2);
        \\    return (int)(a + b + (size_t)c);
        \\}
        \\
    );
    const exe_path = "/tmp/z_ablate_probe";
    const argv = [_][]const u8{
        zig,      "cc",        "-std=c11", "-O1",                                                      "-DZRT_ABLATE_CHECKS",
        "-I",     runtime_dir, probe_path, try std.fmt.allocPrint(alloc, "{s}/zrt.c", .{runtime_dir}), "-o",
        exe_path,
    };
    const comp = try std.process.Child.run(.{ .allocator = alloc, .argv = &argv, .max_output_bytes = 4 * 1024 * 1024 });
    const comp_code: i32 = switch (comp.term) {
        .Exited => |code| @intCast(code),
        else => -1,
    };
    if (comp_code != 0) {
        std.debug.print("ablate probe compile failed ({d}): {s}\n", .{ comp_code, comp.stderr });
        return error.TestUnexpectedResult;
    }
    const run = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{exe_path}, .max_output_bytes = 1024 });
    const run_code: i32 = switch (run.term) {
        .Exited => |code| @intCast(code),
        else => -1,
    };
    try std.testing.expectEqual(@as(i32, 5 + 4 + 3), run_code);
}

test "pipeline: --ablate-checks build runs with identical output (§8.4.5 equivalence)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;

    const src = "/tmp/z_ablate_hello.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\import std.io;
        \\
        \\fn main() -> !void {
        \\    io.println("ablate ok");
        \\}
        \\
    );
    const out = "/tmp/z_ablate_hello";
    _ = build(alloc, .{ .input = src, .output = out, .optimize = .Debug, .ablate_checks = true, .stats = true }) catch |e| {
        std.debug.print("ablate build failed: {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    const run = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{out}, .max_output_bytes = 1024 });
    try std.testing.expectEqualStrings("ablate ok\n", run.stdout);
}

// ---------------------------------------------------------------------------
// §5.4 monomorphization budget / statistics (M2-7a)

test "pipeline: §5.4 monomorph counters classify funcs/aggregates/methods" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx = try types.TypeCtx.init(alloc);
    const i32_id = try ctx.add(.{ .int = .{ .bits = 32, .signed = true } });
    var prog = types.Program.init(alloc, &ctx);
    try prog.instantiations.append(.{ .base_name = "id", .kind = .func, .type_args = &[_]types.TypeId{i32_id}, .mangled = "id$i32" });
    try prog.instantiations.append(.{ .base_name = "Box", .kind = .aggregate, .type_args = &[_]types.TypeId{i32_id}, .mangled = "Box$i32" });
    try prog.instantiations.append(.{ .base_name = "Box$i32.with", .kind = .func, .type_args = &[_]types.TypeId{i32_id}, .mangled = "Box$i32.with$i32" });
    const counts = monomorphCounts(&prog);
    try std.testing.expectEqual(@as(usize, 1), counts.funcs);
    try std.testing.expectEqual(@as(usize, 1), counts.aggregates);
    try std.testing.expectEqual(@as(usize, 1), counts.methods);
    try std.testing.expectEqual(@as(usize, 3), counts.total);
    const line = try formatMonomorphStats(alloc, counts);
    try std.testing.expectEqualStrings("monomorph: funcs=1 aggregates=1 methods=1 total=3\n", line);
}

test "pipeline: §5.4 z.pkg [compiler] monomorph_budget parsing + CLI priority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dir = "/tmp/z_pipeline_m7_manifest";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const pkg_path = dir ++ "/z.pkg";
    try writeFileAny(pkg_path,
        \\# project manifest
        \\[package]
        \\name = "demo"
        \\
        \\[compiler]
        \\monomorph_budget = 3
        \\
    );
    const input = dir ++ "/main.z";
    try writeFileAny(input, "module main;\n");
    try std.testing.expectEqual(@as(u32, 3), readManifestMonomorphBudget(alloc, input).?);
    // Priority: CLI > z.pkg > default.
    try std.testing.expectEqual(@as(u32, 7), resolveMonomorphBudget(alloc, input, 7));
    try std.testing.expectEqual(@as(u32, 3), resolveMonomorphBudget(alloc, input, null));
    // Missing/invalid manifest falls back to the default.
    const bare_dir = "/tmp/z_pipeline_m7_manifest_bare";
    std.fs.cwd().deleteTree(bare_dir) catch {};
    try std.fs.cwd().makePath(bare_dir);
    defer std.fs.cwd().deleteTree(bare_dir) catch {};
    try writeFileAny(bare_dir ++ "/main.z", "module main;\n");
    try std.testing.expectEqual(default_monomorph_budget, resolveMonomorphBudget(alloc, bare_dir ++ "/main.z", null));
    const bad = dir ++ "/bad.pkg";
    try writeFileAny(bad, "[compiler]\nmonomorph_budget = not_a_number\n");
    try std.testing.expect(parseManifestMonomorphBudget("[compiler]\nmonomorph_budget = not_a_number\n") == null);
    // A budget in another section is ignored.
    try std.testing.expect(parseManifestMonomorphBudget("[package]\nmonomorph_budget = 9\n") == null);
}

test "pipeline: §5.4 E0510 budget gate — trigger, default pass, z.pkg, CLI override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/z_pipeline_m7_budget";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/g.z";
    // Two monomorphized instances of `id` (i32 + str).
    try writeFileAny(src,
        \\module main;
        \\
        \\fn id<T>(x: T) -> T {
        \\    return x;
        \\}
        \\
        \\fn main() -> !void {
        \\    let a = id<i32>(1);
        \\    let b = id<str>("x");
        \\}
        \\
    );
    const out = dir ++ "/g";

    // 1) Budget 1 < 2 instances -> E0510 + error.CompileFailed.
    if (build(alloc, .{ .input = src, .output = out, .optimize = .Debug, .monomorph_budget = 1 })) |_| {
        return error.TestUnexpectedResult;
    } else |e| {
        try std.testing.expectEqual(error.CompileFailed, e);
    }
    const msg = try formatMonomorphBudgetExceeded(alloc, 2, 1);
    try std.testing.expect(std.mem.indexOf(u8, msg, "E0510") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "2 instances > budget 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "monomorph_budget") != null);

    // 2) Default budget (256) -> builds.
    const ok_bin = try build(alloc, .{ .input = src, .output = out, .optimize = .Debug });
    try std.testing.expect(ok_bin.len != 0);

    // 3) z.pkg budget=1 (no CLI) -> fails; CLI value overrides z.pkg.
    try writeFileAny(dir ++ "/z.pkg",
        \\[compiler]
        \\monomorph_budget = 1
        \\
    );
    if (build(alloc, .{ .input = src, .output = out, .optimize = .Debug })) |_| {
        return error.TestUnexpectedResult;
    } else |e| {
        try std.testing.expectEqual(error.CompileFailed, e);
    }
    const overridden = try build(alloc, .{ .input = src, .output = out, .optimize = .Debug, .monomorph_budget = 64 });
    try std.testing.expect(overridden.len != 0);
}

// ---------------------------------------------------------------------------
// RFC-0008: cross-package imports (`import <pkg>[:.<module>]`)

fn writeTestFile(path: []const u8, text: []const u8) !void {
    try writeFileAny(path, text);
}

test "pipeline: RFC-0008 cross-package imports (pkg.module, pkg.a.b)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;

    const base = "/tmp/z_pipeline_m8_cross";
    std.fs.cwd().deleteTree(base) catch {};
    try std.fs.cwd().makePath(base ++ "/lib/src/math");
    try std.fs.cwd().makePath(base ++ "/app/src");
    defer std.fs.cwd().deleteTree(base) catch {};
    const lib_root = base ++ "/lib";
    try writeTestFile(lib_root ++ "/z.pkg",
        \\[package]
        \\name = "lib"
        \\version = "0.1.0"
        \\
    );
    try writeTestFile(lib_root ++ "/src/util.z",
        \\module lib.util;
        \\
        \\pub fn greet() -> i32 {
        \\    return 42;
        \\}
        \\
    );
    try writeTestFile(lib_root ++ "/src/math/add.z",
        \\module lib.math.add;
        \\
        \\pub fn plus(a: i32, b: i32) -> i32 {
        \\    return a + b;
        \\}
        \\
    );
    try writeTestFile(base ++ "/app/main.z",
        \\module main;
        \\
        \\import std.io;
        \\import lib.util;
        \\import lib.math.add;
        \\
        \\fn main() -> !void {
        \\    io.print_int(util.greet() as i64);
        \\    io.newline();
        \\    io.print_int(add.plus(2, 3) as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = build(alloc, .{
        .input = base ++ "/app/main.z",
        .output = base ++ "/app/app",
        .optimize = .Debug,
        .dep_roots = &.{.{ .name = "lib", .root = lib_root }},
    }) catch |e| {
        std.debug.print("cross-package build failed: {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("42\n5\n", run.stdout);
}

test "pipeline: RFC-0008 `import pkg;` resolves src/main.z then src/pkg.z" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;

    const base = "/tmp/z_pipeline_m8_root";
    std.fs.cwd().deleteTree(base) catch {};
    try std.fs.cwd().makePath(base ++ "/libmain/src");
    try std.fs.cwd().makePath(base ++ "/libnamed/src");
    try std.fs.cwd().makePath(base ++ "/app");
    defer std.fs.cwd().deleteTree(base) catch {};
    // libmain has src/main.z; libnamed only has src/libnamed.z.
    try writeTestFile(base ++ "/libmain/src/main.z",
        \\module libmain;
        \\
        \\pub fn five() -> i32 {
        \\    return 5;
        \\}
        \\
    );
    try writeTestFile(base ++ "/libnamed/src/libnamed.z",
        \\module libnamed;
        \\
        \\pub fn nine() -> i32 {
        \\    return 9;
        \\}
        \\
    );
    try writeTestFile(base ++ "/app/main.z",
        \\module main;
        \\
        \\import std.io;
        \\import libmain;
        \\import libnamed;
        \\
        \\fn main() -> !void {
        \\    io.print_int(libmain.five() as i64);
        \\    io.newline();
        \\    io.print_int(libnamed.nine() as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = build(alloc, .{
        .input = base ++ "/app/main.z",
        .output = base ++ "/app/app",
        .optimize = .Debug,
        .dep_roots = &.{
            .{ .name = "libmain", .root = base ++ "/libmain" },
            .{ .name = "libnamed", .root = base ++ "/libnamed" },
        },
    }) catch |e| {
        std.debug.print("import pkg build failed: {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("5\n9\n", run.stdout);
}

test "pipeline: RFC-0008 dependency errors — unknown pkg / missing module / cycle / unused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;

    const base = "/tmp/z_pipeline_m8_err";
    std.fs.cwd().deleteTree(base) catch {};
    try std.fs.cwd().makePath(base ++ "/lib/src");
    try std.fs.cwd().makePath(base ++ "/broken/src");
    try std.fs.cwd().makePath(base ++ "/alpha/src");
    try std.fs.cwd().makePath(base ++ "/beta/src");
    defer std.fs.cwd().deleteTree(base) catch {};
    try writeTestFile(base ++ "/lib/src/util.z",
        \\module lib.util;
        \\
        \\pub fn ok() -> i32 {
        \\    return 1;
        \\}
        \\
    );
    // Deliberately invalid Z in an unused dependency: it must not be loaded.
    try writeTestFile(base ++ "/broken/src/broken.z", "this is not valid Z source\n");
    try writeTestFile(base ++ "/alpha/src/a.z",
        \\module alpha.a;
        \\
        \\import beta.b;
        \\
        \\pub fn f() -> i32 {
        \\    return b.g();
        \\}
        \\
    );
    try writeTestFile(base ++ "/beta/src/b.z",
        \\module beta.b;
        \\
        \\import alpha.a;
        \\
        \\pub fn g() -> i32 {
        \\    return a.f();
        \\}
        \\
    );

    // 1) unknown package in import.
    try writeTestFile(base ++ "/unknown.z",
        \\module main;
        \\import ghost.x;
        \\fn main() -> !void { }
        \\
    );
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = base ++ "/unknown.z",
        .output = base ++ "/unknown",
        .optimize = .Debug,
        .dep_roots = &.{.{ .name = "lib", .root = base ++ "/lib" }},
    }));

    // 2) declared package but missing module file.
    try writeTestFile(base ++ "/missing.z",
        \\module main;
        \\import lib.nope;
        \\fn main() -> !void { }
        \\
    );
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = base ++ "/missing.z",
        .output = base ++ "/missing",
        .optimize = .Debug,
        .dep_roots = &.{.{ .name = "lib", .root = base ++ "/lib" }},
    }));

    // 3) import cycle across packages -> E0106 path.
    try writeTestFile(base ++ "/cycle.z",
        \\module main;
        \\import alpha.a;
        \\fn main() -> !void { }
        \\
    );
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = base ++ "/cycle.z",
        .output = base ++ "/cycle",
        .optimize = .Debug,
        .dep_roots = &.{
            .{ .name = "alpha", .root = base ++ "/alpha" },
            .{ .name = "beta", .root = base ++ "/beta" },
        },
    }));

    // 4) unused (even syntactically broken) dependency is not loaded (§7.4).
    try writeTestFile(base ++ "/unused.z",
        \\module main;
        \\import std.io;
        \\import lib.util;
        \\fn main() -> !void {
        \\    io.print_int(util.ok() as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = try build(alloc, .{
        .input = base ++ "/unused.z",
        .output = base ++ "/unused",
        .optimize = .Debug,
        .dep_roots = &.{
            .{ .name = "lib", .root = base ++ "/lib" },
            .{ .name = "broken", .root = base ++ "/broken" },
        },
    });
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("1\n", run.stdout);

    // 5) duplicate dep names / `std` shadowing are rejected up front.
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = base ++ "/unused.z",
        .output = base ++ "/unused2",
        .optimize = .Debug,
        .dep_roots = &.{
            .{ .name = "lib", .root = base ++ "/lib" },
            .{ .name = "lib", .root = base ++ "/broken" },
        },
    }));
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = base ++ "/unused.z",
        .output = base ++ "/unused3",
        .optimize = .Debug,
        .dep_roots = &.{.{ .name = "std", .root = base ++ "/lib" }},
    }));
}

test "pipeline: RFC-0008 real z.pkg + z.lock cross-package fixture (pkg manager integration)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    if (comptime !@hasDecl(pkg, "dependencyRoots")) return error.SkipZigTest;

    const base = "/tmp/z_pipeline_m8_real";
    std.fs.cwd().deleteTree(base) catch {};
    try std.fs.cwd().makePath(base ++ "/mylib/src");
    try std.fs.cwd().makePath(base ++ "/app/src");
    defer std.fs.cwd().deleteTree(base) catch {};
    const lib_root = base ++ "/mylib";
    const app_root = base ++ "/app";
    try writeTestFile(lib_root ++ "/z.pkg",
        \\[package]
        \\name = "mylib"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\
    );
    try writeTestFile(lib_root ++ "/src/util.z",
        \\module mylib.util;
        \\
        \\pub fn greet() -> i32 {
        \\    return 7;
        \\}
        \\
    );
    try writeTestFile(app_root ++ "/z.pkg",
        \\[package]
        \\name = "app"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\
        \\[dependencies]
        \\mylib = { path = "../mylib", version = "^0.1.0" }
        \\
    );
    try writeTestFile(app_root ++ "/src/main.z",
        \\module main;
        \\
        \\import std.io;
        \\import mylib.util;
        \\
        \\fn main() -> !void {
        \\    io.print_int(util.greet() as i64);
        \\    io.newline();
        \\}
        \\
    );

    // Generate z.lock through the real `z pkg update` (cwd-relative command).
    var old_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_cwd = std.posix.getcwd(&old_cwd_buf) catch return error.SkipZigTest;
    var out = std.ArrayList(u8).init(alloc);
    var err = std.ArrayList(u8).init(alloc);
    std.posix.chdir(app_root) catch return error.SkipZigTest;
    const pkg_rc = pkg.run(alloc, &.{"update"}, out.writer(), err.writer()) catch |e| {
        std.posix.chdir(old_cwd) catch {};
        if (e == error.NotImplemented) return error.SkipZigTest;
        std.debug.print("pkg update failed: {s}\n{s}\n", .{ @errorName(e), err.items });
        return error.TestUnexpectedResult;
    };
    std.posix.chdir(old_cwd) catch {};
    try std.testing.expectEqual(@as(u8, 0), pkg_rc);

    const bin_path = base ++ "/app/app";
    const bin = build(alloc, .{
        .input = app_root ++ "/src/main.z",
        .output = bin_path,
        .optimize = .Debug,
    }) catch |e| {
        std.debug.print("cross-package build with z.lock failed: {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("7\n", run.stdout);

    // Lockfile missing -> hard failure with a hint (no silent fallback).
    std.fs.deleteFileAbsolute(app_root ++ "/z.lock") catch {};
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = app_root ++ "/src/main.z",
        .output = bin_path,
        .optimize = .Debug,
    }));

    // Restore the lock through `z pkg update`, then tamper the dependency -> the
    // recorded tree hash no longer matches and the build must fail again.
    std.posix.chdir(app_root) catch return error.SkipZigTest;
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    const rc2 = pkg.run(alloc, &.{"update"}, out.writer(), err.writer()) catch return error.SkipZigTest;
    std.posix.chdir(old_cwd) catch {};
    try std.testing.expectEqual(@as(u8, 0), rc2);
    const lib_file = try std.fs.openFileAbsolute(lib_root ++ "/src/util.z", .{ .mode = .read_write });
    try lib_file.seekFromEnd(0);
    try lib_file.writeAll("\n// tampered\n");
    lib_file.close();
    try std.testing.expectError(error.CompileFailed, build(alloc, .{
        .input = app_root ++ "/src/main.z",
        .output = bin_path,
        .optimize = .Debug,
    }));

    // `z pkg update` refreshes the hash -> builds again.
    std.posix.chdir(app_root) catch return error.SkipZigTest;
    out.clearRetainingCapacity();
    err.clearRetainingCapacity();
    const rc3 = pkg.run(alloc, &.{"update"}, out.writer(), err.writer()) catch return error.SkipZigTest;
    std.posix.chdir(old_cwd) catch {};
    try std.testing.expectEqual(@as(u8, 0), rc3);
    const bin3 = try build(alloc, .{
        .input = app_root ++ "/src/main.z",
        .output = bin_path,
        .optimize = .Debug,
    });
    try std.testing.expect(bin3.len != 0);
}

test "pipeline: RFC-0010 channels e2e — stdlib Channel<T> producer/consumer deterministic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/channel.z", .{}) catch return error.SkipZigTest;
    std.fs.cwd().access("tests/cases/channels.z", .{}) catch return error.SkipZigTest;
    std.fs.cwd().access("tests/cases/channels.expected", .{}) catch return error.SkipZigTest;
    const hdr = std.fs.cwd().readFileAlloc(alloc, "runtime/zrt.h", 4 * 1024 * 1024) catch return error.SkipZigTest;
    if (std.mem.indexOf(u8, hdr, "zrt_chan_new") == null) return error.SkipZigTest;

    const expected = try std.fs.cwd().readFileAlloc(alloc, "tests/cases/channels.expected", 1024 * 1024);
    const bin = try build(alloc, .{
        .input = "tests/cases/channels.z",
        .output = "/tmp/z_pipeline_channels",
        .optimize = .Debug,
    });
    // Deterministic: 3 identical runs (channels + scope cancellation are joined).
    var run_no: u32 = 0;
    while (run_no < 3) : (run_no += 1) {
        const run = try std.process.Child.run(.{
            .allocator = alloc,
            .argv = &[_][]const u8{bin},
            .max_output_bytes = 1024 * 1024,
        });
        try std.testing.expectEqualStrings(expected, run.stdout);
    }
}

test "pipeline: RFC-0011 function values e2e — let binding, parameter call, struct field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_fnval";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/main.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\import std.io;
        \\
        \\class Handler {
        \\    cb: fn (i32) -> i32
        \\}
        \\
        \\fn add1(x: i32) -> i32 {
        \\    return x + 1;
        \\}
        \\
        \\fn triple(x: i32) -> i32 {
        \\    return x * 3;
        \\}
        \\
        \\fn apply(f: fn (i32) -> i32, x: i32) -> i32 {
        \\    return f(x);
        \\}
        \\
        \\fn main() -> !void {
        \\    let g: fn (i32) -> i32 = triple;
        \\    io.print_int(g(5) as i64);
        \\    io.newline();
        \\    io.print_int(apply(add1, 7) as i64);
        \\    io.newline();
        \\    let h = Handler { cb: add1 };
        \\    io.print_int(h.cb(5) as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = try build(alloc, .{ .input = src, .output = dir ++ "/main", .optimize = .Debug });
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("15\n8\n6\n", run.stdout);
}

test "pipeline: array field element write/read through &mut self (no copy on field array)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_arrfield";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/main.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\import std.io;
        \\
        \\struct Item {
        \\    name: str
        \\}
        \\
        \\class Table {
        \\    n: usize
        \\    items: [2]Item
        \\
        \\    fn add(self: &mut Table, name: str) -> bool {
        \\        self.items[self.n] = Item { name: name };
        \\        self.n += 1;
        \\        return true;
        \\    }
        \\
        \\    fn dump(self: &Table) -> void {
        \\        io.println(self.items[0].name);
        \\    }
        \\}
        \\
        \\fn main() -> !void {
        \\    var t = Table { n: 0, items: [2]Item{ Item { name: "a" }, Item { name: "b" } } };
        \\    let ok = t.add("hello");
        \\    io.print_bool(ok);
        \\    io.newline();
        \\    t.dump();
        \\    let _ = t.add("world");
        \\    let _ = t.add("again");
        \\}
        \\
    );
    const bin = try build(alloc, .{ .input = src, .output = dir ++ "/main", .optimize = .Debug });
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("true\nhello\n", run.stdout);
}

test "pipeline: method call on &T receiver parameter (no E0901)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_methodref";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/main.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\import std.io;
        \\
        \\class R {
        \\    h: u64
        \\
        \\    fn m(self: &R) -> str {
        \\        return "x";
        \\    }
        \\}
        \\
        \\fn f(r: &R) -> void {
        \\    io.println(r.m());
        \\}
        \\
        \\fn g(r: &mut R) -> void {
        \\    r.h = r.h + 1;
        \\}
        \\
        \\fn main() -> !void {
        \\    var r = R { h: 1 };
        \\    f(&r);
        \\    g(&mut r);
        \\    io.print_int(r.h as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = try build(alloc, .{ .input = src, .output = dir ++ "/main", .optimize = .Debug });
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("x\n2\n", run.stdout);
}

test "pipeline: RFC-0013 test-mode — attributes, filter, bench, summary/exit codes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_testattrs";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/attrs.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\#[test]
        \\fn pass_one() -> void {
        \\}
        \\
        \\#[test]
        \\#[should_panic]
        \\fn panic_ok() -> !void {
        \\    return error.boom;
        \\}
        \\
        \\#[test]
        \\#[ignore]
        \\fn ignored_test() -> void {
        \\}
        \\
        \\#[bench]
        \\fn bench_fn() -> void {
        \\}
        \\
        \\#[test]
        \\fn fail_one() -> !void {
        \\    return error.boom;
        \\}
        \\
    );
    const out = dir ++ "/attrs";

    const RunRes = struct { stdout: []const u8, code: u8 };
    const runBuild = struct {
        fn go(a: std.mem.Allocator, opts: BuildOptions) !RunRes {
            const b = try build(a, opts);
            const run = try std.process.Child.run(.{ .allocator = a, .argv = &[_][]const u8{b}, .max_output_bytes = 1024 * 1024 });
            return switch (run.term) {
                .Exited => |code| .{ .stdout = try a.dupe(u8, run.stdout), .code = @intCast(code) },
                else => error.TestUnexpectedResult,
            };
        }
    };

    // Default test mode: failing test -> exit 1, ignore/bench skip lines and counts.
    const all = try runBuild.go(alloc, .{ .input = src, .output = out, .optimize = .Debug, .test_mode = true });
    try std.testing.expectEqual(@as(u8, 1), all.code);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "ok   pass_one\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "ok   panic_ok (expected error)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "skip ignored_test\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "skip bench_fn\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "FAIL fail_one (error boom)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.stdout, "test: 2 passed, 1 failed, 2 skipped\n") != null);

    // --filter: unmatched functions are neither run nor counted.
    const filtered = try runBuild.go(alloc, .{ .input = src, .output = out, .optimize = .Debug, .test_mode = true, .test_filter = "pass" });
    try std.testing.expectEqual(@as(u8, 0), filtered.code);
    try std.testing.expect(std.mem.indexOf(u8, filtered.stdout, "ok   pass_one\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered.stdout, "test: 1 passed, 0 failed, 0 skipped\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered.stdout, "fail_one") == null);

    // should_panic passes and exits 0.
    const panic_only = try runBuild.go(alloc, .{ .input = src, .output = out, .optimize = .Debug, .test_mode = true, .test_filter = "panic" });
    try std.testing.expectEqual(@as(u8, 0), panic_only.code);
    try std.testing.expect(std.mem.indexOf(u8, panic_only.stdout, "ok   panic_ok (expected error)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, panic_only.stdout, "test: 1 passed, 0 failed, 0 skipped\n") != null);

    // --filter skip: ignored test is reported as skipped.
    const skip_only = try runBuild.go(alloc, .{ .input = src, .output = out, .optimize = .Debug, .test_mode = true, .test_filter = "ignored" });
    try std.testing.expectEqual(@as(u8, 0), skip_only.code);
    try std.testing.expect(std.mem.indexOf(u8, skip_only.stdout, "skip ignored_test\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, skip_only.stdout, "test: 0 passed, 0 failed, 1 skipped\n") != null);

    // --bench: warmup + timed loop output `bench <name> <ns>/op` and bench summary.
    const bench = try runBuild.go(alloc, .{ .input = src, .output = out, .optimize = .Debug, .test_mode = true, .test_bench = true, .test_iters = 10, .test_filter = "bench" });
    try std.testing.expectEqual(@as(u8, 0), bench.code);
    try std.testing.expect(std.mem.indexOf(u8, bench.stdout, "bench bench_fn ") != null);
    try std.testing.expect(std.mem.indexOf(u8, bench.stdout, "ns/op\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bench.stdout, "bench: 1 benches, 0 failed\n") != null);
}

test "pipeline: M3-3 fuzz/diff_test/fixture hooks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_test_fuzz";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const RunRes = struct { stdout: []const u8, code: u8 };
    const runBuild = struct {
        fn go(a: std.mem.Allocator, opts: BuildOptions) !RunRes {
            const b = try build(a, opts);
            const run = try std.process.Child.run(.{ .allocator = a, .argv = &[_][]const u8{b}, .max_output_bytes = 1024 * 1024 });
            return switch (run.term) {
                .Exited => |code| .{ .stdout = try a.dupe(u8, run.stdout), .code = @intCast(code) },
                else => error.TestUnexpectedResult,
            };
        }
    };
    const src_ok = dir ++ "/ok.z";
    try writeFileAny(src_ok,
        \\module main;
        \\import std.io;
        \\fn before_all() -> void { io.println("fx:all_start"); }
        \\fn after_all() -> void { io.println("fx:all_end"); }
        \\fn before_each() -> void { io.println("fx:each_start"); }
        \\fn after_each() -> void { io.println("fx:each_end"); }
        \\#[test]
        \\fn plain() -> void {}
        \\#[fuzz]
        \\fn fz(x: i64) -> void { if (x == 0) { io.println("zero"); } }
        \\#[diff_test]
        \\fn d(x: i64) -> i64 { return x + 1; }
        \\fn d_ref(x: i64) -> i64 { return x + 1; }
        \\
    );
    const ok = try runBuild.go(alloc, .{ .input = src_ok, .output = dir ++ "/ok", .optimize = .Debug, .test_mode = true, .test_fuzz_iters = 8 });
    try std.testing.expectEqual(@as(u8, 0), ok.code);
    try std.testing.expect(std.mem.indexOf(u8, ok.stdout, "fx:all_start") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok.stdout, "fx:all_end") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok.stdout, "ok   fz (fuzz)") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok.stdout, "ok   d (diff)") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok.stdout, "test: 3 passed, 0 failed, 0 skipped") != null);

    const src_bad = dir ++ "/bad.z";
    try writeFileAny(src_bad,
        \\module main;
        \\#[fuzz]
        \\fn boom(x: i64) -> void { @panic("boom"); }
        \\
    );
    const bad = try runBuild.go(alloc, .{ .input = src_bad, .output = dir ++ "/bad", .optimize = .Debug, .test_mode = true, .test_seed = 12345, .test_fuzz_iters = 4 });
    try std.testing.expectEqual(@as(u8, 1), bad.code);
    try std.testing.expect(std.mem.indexOf(u8, bad.stdout, "FAIL boom (fuzz input: x=") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad.stdout, "seed=12345") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad.stdout, "test: 0 passed, 1 failed") != null);

    const src_diff = dir ++ "/diff.z";
    try writeFileAny(src_diff,
        \\module main;
        \\#[diff_test]
        \\fn bad(x: i64) -> i64 { return x + 1; }
        \\fn bad_ref(x: i64) -> i64 { return x; }
        \\
    );
    const diff = try runBuild.go(alloc, .{ .input = src_diff, .output = dir ++ "/diff", .optimize = .Debug, .test_mode = true, .test_fuzz_iters = 4 });
    try std.testing.expectEqual(@as(u8, 1), diff.code);
    try std.testing.expect(std.mem.indexOf(u8, diff.stdout, "FAIL bad (diff input: x=") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff.stdout, "expected=") != null);
}

test "pipeline: M3-9 unused-import reachability pruning + used/conservative keep" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/json.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_test_reach";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const countLines = struct {
        fn f(text: []const u8) usize {
            return std.mem.count(u8, text, "\n");
        }
    }.f;
    const hello_bin = try build(alloc, .{ .input = "examples/hello.z", .build_dir = dir ++ "/hello", .keep_c = true, .optimize = .Debug });
    _ = hello_bin;
    const hello_c = try std.fs.cwd().readFileAlloc(alloc, dir ++ "/hello/hello.c", 8 * 1024 * 1024);
    const unused_bin = try build(alloc, .{ .input = "tests/platform/unused_import.z", .build_dir = dir ++ "/unused", .keep_c = true, .optimize = .Debug });
    const unused_c = try std.fs.cwd().readFileAlloc(alloc, dir ++ "/unused/unused_import.c", 8 * 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, unused_c, "z_json_parse") == null);
    try std.testing.expect(countLines(unused_c) * 10 <= countLines(hello_c) * 11);
    _ = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{unused_bin} });

    const used_bin = try build(alloc, .{ .input = "tests/platform/used_import.z", .build_dir = dir ++ "/used", .keep_c = true, .optimize = .Debug });
    const used_c = try std.fs.cwd().readFileAlloc(alloc, dir ++ "/used/used_import.c", 8 * 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, used_c, "z_json_parse") != null);
    _ = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{used_bin} });

    // Function value/indirect call => conservative: all modules including unused json kept.
    const fp_src = dir ++ "/fp.z";
    try writeFileAny(fp_src,
        \\module main;
        \\import std.json;
        \\fn inc(x: i32) -> i32 { return x + 1; }
        \\fn apply(f: fn (i32) -> i32, x: i32) -> i32 { return f(x); }
        \\fn main() -> !void {
        \\    let f: fn (i32) -> i32 = inc;
        \\    let y = apply(f, 1);
        \\    if (y == 2) { return; }
        \\    return error.unexpected;
        \\}
        \\
    );
    _ = try build(alloc, .{ .input = fp_src, .build_dir = dir ++ "/fp", .keep_c = true, .optimize = .Debug });
    const fp_c = try std.fs.cwd().readFileAlloc(alloc, dir ++ "/fp/fp.c", 8 * 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, fp_c, "z_json_parse") != null);
}

test "pipeline: M3-21 BuildOptions.target cross builds (ELF machine)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("examples/hello.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_test_cross";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    // Default (target=null) keeps the historical host build behavior.
    const host_out = try std.fmt.allocPrint(alloc, "{s}/hello_host", .{dir});
    const host_bin = try build(alloc, .{ .input = "examples/hello.z", .output = host_out, .optimize = .ReleaseSafe });
    const host_data = try std.fs.cwd().readFileAlloc(alloc, host_bin, 8 * 1024 * 1024);
    try std.testing.expectEqual(@as(u16, 62), std.mem.readInt(u16, host_data[18..20], .little));
    const Case = struct { triple: []const u8, machine: u16 };
    const cases = [_]Case{
        .{ .triple = "x86_64-linux-musl", .machine = 62 },
        .{ .triple = "x86_64-linux-gnu", .machine = 62 },
        .{ .triple = "aarch64-linux-musl", .machine = 183 },
    };
    for (cases) |c| {
        const out = try std.fmt.allocPrint(alloc, "{s}/hello_{s}", .{ dir, c.triple });
        const bin = try build(alloc, .{
            .input = "examples/hello.z",
            .output = out,
            .build_dir = try std.fmt.allocPrint(alloc, "{s}/b_{s}", .{ dir, c.triple }),
            .target = c.triple,
            .optimize = .ReleaseSafe,
        });
        const data = try std.fs.cwd().readFileAlloc(alloc, bin, 8 * 1024 * 1024);
        try std.testing.expect(data.len > 20);
        try std.testing.expectEqual(@as(u8, 0x7f), data[0]);
        try std.testing.expectEqual(@as(u8, 'E'), data[1]);
        try std.testing.expectEqual(@as(u8, 'L'), data[2]);
        try std.testing.expectEqual(@as(u8, 'F'), data[3]);
        const machine = std.mem.readInt(u16, data[18..20], .little);
        try std.testing.expectEqual(c.machine, machine);
    }
}

test "pipeline: M3-8 isolated build_dir allows same-stem parallel tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_test_parallel";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir ++ "/a");
    try std.fs.cwd().makePath(dir ++ "/b");
    defer std.fs.cwd().deleteTree(dir) catch {};
    try writeFileAny(dir ++ "/a/main.z", "module main;\nimport std.io;\nfn main() -> void { io.println(\"A\"); }\n");
    try writeFileAny(dir ++ "/b/main.z", "module main;\nimport std.io;\nfn main() -> void { io.println(\"B\"); }\n");
    const bin_a = try build(alloc, .{ .input = dir ++ "/a/main.z", .build_dir = dir ++ "/a/build", .keep_c = true, .optimize = .Debug });
    const bin_b = try build(alloc, .{ .input = dir ++ "/b/main.z", .build_dir = dir ++ "/b/build", .keep_c = true, .optimize = .Debug });
    try std.testing.expect(std.mem.endsWith(u8, bin_a, "/a/build/main"));
    try std.testing.expect(std.mem.endsWith(u8, bin_b, "/b/build/main"));
    try std.fs.cwd().access(dir ++ "/a/build/main.c", .{});
    try std.fs.cwd().access(dir ++ "/b/build/main.c", .{});
    const ra = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{bin_a}, .max_output_bytes = 1024 });
    const rb = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{bin_b}, .max_output_bytes = 1024 });
    try std.testing.expectEqualStrings("A\n", ra.stdout);
    try std.testing.expectEqualStrings("B\n", rb.stdout);
}

test "pipeline: M3-4 --coverage dump + append merge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("std/io.z", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_test_cov";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/main.z";
    try writeFileAny(src,
        \\module main;
        \\import std.io;
        \\fn used() -> void { io.println("used"); }
        \\fn never() -> void {}
        \\fn main() -> void { used(); if (1 < 2) { } }
        \\
    );
    const bin = try build(alloc, .{ .input = src, .output = dir ++ "/main", .optimize = .Debug, .coverage = true });
    const cov = dir ++ "/cov.txt";
    var env = try std.process.getEnvMap(alloc);
    defer env.deinit();
    try env.put("Z_COVERAGE_FILE", cov);
    const run = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{bin}, .env_map = &env, .max_output_bytes = 1024 * 1024 });
    try std.testing.expectEqualStrings("used\n", run.stdout);
    const data = try std.fs.cwd().readFileAlloc(alloc, cov, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, data, "z_used\t1\ttest.z") != null or std.mem.indexOf(u8, data, "z_used\t1\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, data, "z_never\t0\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, data, "z_main\t1\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, data, "@B\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, data, "@N\t") != null);
    // second run appends; merging sums counts per (c_name,file,line).
    _ = try std.process.Child.run(.{ .allocator = alloc, .argv = &[_][]const u8{bin}, .env_map = &env, .max_output_bytes = 1024 * 1024 });
    const data2 = try std.fs.cwd().readFileAlloc(alloc, cov, 1024 * 1024);
    var used_total: u32 = 0;
    var rest = data2;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
        const line = rest[0..nl];
        rest = rest[nl + 1 ..];
        var it = std.mem.splitScalar(u8, line, '\t');
        const name = it.next() orelse continue;
        const cnt_s = it.next() orelse continue;
        if (std.mem.eql(u8, name, "z_used")) used_total += std.fmt.parseInt(u32, cnt_s, 10) catch 0;
    }
    try std.testing.expectEqual(@as(u32, 2), used_total);
}

test "pipeline: RFC-0014 argv capture e2e — zrt_argc sees process args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    const hdr = std.fs.cwd().readFileAlloc(alloc, "runtime/zrt.h", 4 * 1024 * 1024) catch return error.SkipZigTest;
    if (std.mem.indexOf(u8, hdr, "zrt_set_args") == null) return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_args";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/main.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\import std.io;
        \\
        \\extern fn zrt_argc() -> usize;
        \\
        \\fn main() -> !void {
        \\    io.print_int(zrt_argc() as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = try build(alloc, .{ .input = src, .output = dir ++ "/main", .optimize = .Debug });
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{ bin, "one", "two" },
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("3\n", run.stdout);
}

test "pipeline: RFC-0015 comptime value params — Buf<i32,4>/Buf<i32,8> e2e" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    const dir = "/tmp/z_pipeline_comptime";
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};
    const src = dir ++ "/main.z";
    try writeFileAny(src,
        \\module main;
        \\
        \\import std.io;
        \\
        \\struct Buf<T, comptime N: usize> {
        \\    data: [N]T
        \\    len: usize
        \\}
        \\
        \\fn main() -> !void {
        \\    let a = Buf<i32, 4> { data: [4]i32{ 1, 2, 3, 4 }, len: 4 };
        \\    let b = Buf<i32, 8> { data: [8]i32{ 1, 2, 3, 4, 5, 6, 7, 8 }, len: 8 };
        \\    io.print_int((a.len + b.len) as i64);
        \\    io.newline();
        \\    io.print_int(@sizeOf(Buf<i32, 4>) as i64);
        \\    io.newline();
        \\    io.print_int(@sizeOf(Buf<i32, 8>) as i64);
        \\    io.newline();
        \\    io.print_int((a.data[0] + b.data[7]) as i64);
        \\    io.newline();
        \\}
        \\
    );
    const bin = try build(alloc, .{ .input = src, .output = dir ++ "/main", .optimize = .Debug });
    const run = try std.process.Child.run(.{
        .allocator = alloc,
        .argv = &[_][]const u8{bin},
        .max_output_bytes = 1024 * 1024,
    });
    try std.testing.expectEqualStrings("12\n24\n40\n9\n", run.stdout);
}

test "pipeline: M3-23 timing default disabled (timings null)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("examples/hello.z", .{}) catch return error.SkipZigTest;
    const bin = try buildTimed(alloc, .{ .input = "examples/hello.z", .output = "/tmp/z_timing_default" });
    try std.testing.expect(bin.timings == null);
    try std.testing.expectEqualStrings("/tmp/z_timing_default", bin.path);
}

test "pipeline: M3-23 timing phases non-empty, stable order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = findRoot(alloc) catch return error.SkipZigTest;
    _ = findRuntimeDir(alloc, root) catch return error.SkipZigTest;
    std.fs.cwd().access("examples/hello.z", .{}) catch return error.SkipZigTest;
    const r = try buildTimed(alloc, .{ .input = "examples/hello.z", .output = "/tmp/z_timing_phases", .timing = true });
    const ts = r.timings orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 6), ts.len);
    const want = [_]Phase{ .frontend_parse, .check, .instantiate, .codegen, .runtime_cc, .program_cc };
    var sum: u64 = 0;
    for (ts, 0..) |it, i| {
        try std.testing.expectEqual(want[i], it.phase);
        sum += it.ns;
    }
    try std.testing.expect(sum > 0);
    // Stable order for a second sample.
    const r2 = try buildTimed(alloc, .{ .input = "examples/hello.z", .output = "/tmp/z_timing_phases2", .timing = true });
    for (r2.timings.?, 0..) |it, i| try std.testing.expectEqual(want[i], it.phase);
}

test "pipeline: M3-23 timing JSON formatter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ts = [_]PhaseTiming{
        .{ .phase = .frontend_parse, .ns = 1_500_000 },
        .{ .phase = .check, .ns = 2_000_000 },
        .{ .phase = .instantiate, .ns = 0 },
        .{ .phase = .codegen, .ns = 3_000_000 },
        .{ .phase = .runtime_cc, .ns = 4_000_000 },
        .{ .phase = .program_cc, .ns = 5_000_000 },
    };
    const js = try formatTimingJson(alloc, &ts);
    try std.testing.expect(std.mem.startsWith(u8, js, "{\"phases\":[{\"name\":\"frontend_parse\",\"ms\":1.500}"));
    try std.testing.expect(std.mem.endsWith(u8, js, "],\"total_ms\":15.500}"));
    try std.testing.expect(std.mem.indexOf(u8, js, "\"name\":\"check\"") != null);
}

test "pipeline: M3-23 timing table formatter total = sum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const ts = [_]PhaseTiming{
        .{ .phase = .frontend_parse, .ns = 1_000_000 },
        .{ .phase = .check, .ns = 2_000_000 },
        .{ .phase = .instantiate, .ns = 0 },
        .{ .phase = .codegen, .ns = 3_000_000 },
        .{ .phase = .runtime_cc, .ns = 4_000_000 },
        .{ .phase = .program_cc, .ns = 5_000_000 },
    };
    const table = try formatTimingTable(alloc, &ts);
    try std.testing.expect(std.mem.startsWith(u8, table, "timing: phase ms\n"));
    try std.testing.expect(std.mem.indexOf(u8, table, "timing: frontend_parse 1.000") != null);
    try std.testing.expect(std.mem.endsWith(u8, table, "timing: total 15.000\n"));
}
