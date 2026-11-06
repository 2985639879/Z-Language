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

pub const Optimize = enum { Debug, ReleaseSafe, ReleaseFast };

pub const BuildOptions = struct {
    input: []const u8 = "",
    output: ?[]const u8 = null,
    optimize: Optimize = .ReleaseSafe,
    keep_c: bool = false,
    emit_c: bool = false,
    test_mode: bool = false,
    run_args: []const []const u8 = &.{},
    /// §8.4.5: print safety-check elimination counters + generated C size.
    stats: bool = false,
    /// §8.4.2 ablation (benchmark-only): compile with `-DZRT_ABLATE_CHECKS`.
    /// NEVER use for production builds (spec §8.4.4).
    ablate_checks: bool = false,
    /// §5.4.1 monomorphization budget. Resolution order: this CLI value >
    /// `z.pkg`'s `[compiler] monomorph_budget` > `default_monomorph_budget`.
    monomorph_budget: ?u32 = null,
};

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
    return std.fmt.allocPrint(alloc,
        "error[E0510]: monomorphization budget exceeded: {d} instances > budget {d} " ++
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

const Loader = struct {
    alloc: std.mem.Allocator,
    std_root: []const u8,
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

    fn loadImport(self: *Loader, importer: *Module, imp: ast.ImportDecl) LoadError!void {
        const target = imp.module;
        const path = importFilePath(self.alloc, self.std_root, target) catch {
            importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': M1 only supports `std.*` imports", .{target}) catch {};
            self.failed = true;
            return;
        } orelse {
            importer.diags.errf("E0105", imp.span, "cannot resolve import '{s}': M1 only supports `std.*` imports", .{target}) catch {};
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
        if (self.by_name.get(target)) |_| return; // diamond import: already loaded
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

fn compileUnit(alloc: std.mem.Allocator, root: []const u8, input: []const u8) !*Compiled {
    if (input.len == 0) {
        std.debug.print("z: missing input file\n", .{});
        return error.CompileFailed;
    }
    const std_root = try findStdRoot(alloc, root);
    var loader = Loader{
        .alloc = alloc,
        .std_root = std_root,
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
            m.diags.render(&m.src, std.io.getStdErr().writer()) catch {};
            if (m.diags.hasErrors()) any_errors = true;
        }
    }
    if (any_errors or loader.failed) return error.CompileFailed;
    _ = main_mod;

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
    compiled.program = checker.check(alloc, compiled.ctx, &compiled.merged, &check_diags) catch |e| {
        if (e != error.OutOfMemory) {
            std.debug.print("z: checker internal error: {s}\n", .{@errorName(e)});
            return error.CompileFailed;
        }
        return e;
    };
    if (check_diags.items.items.len != 0) {
        check_diags.render(compiled.main_src, std.io.getStdErr().writer()) catch {};
    }
    if (check_diags.hasErrors()) return error.CompileFailed;
    return compiled;
}

// ---------------------------------------------------------------------------
// Root / toolchain discovery
// ---------------------------------------------------------------------------

fn existsAbsolute(path: []const u8) bool {
    std.fs.accessAbsolute(path, .{}) catch return false;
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
    std.fs.accessAbsolute(probe, .{}) catch {
        // Relative fallback: tests/builds may run with repo root as cwd.
        std.fs.cwd().access("runtime/zrt.c", .{}) catch {
            std.debug.print("z: cannot find the C runtime (looked for '{s}/zrt.c' and 'runtime/zrt.c')\n", .{dir});
            return error.RuntimeNotFound;
        };
        return try alloc.dupe(u8, "runtime");
    };
    return dir;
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

fn emitC(alloc: std.mem.Allocator, compiled: *Compiled, test_mode: bool, stats: ?*codegen.CheckStats) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    const inputs = try moduleInputs(alloc, compiled);
    var cg_diags = diag.DiagBag.init(alloc);
    var prog_ptr: ?*const types.Program = null;
    if (compiled.program) |*p| prog_ptr = p;
    codegen.emit(alloc, .{
        .program = prog_ptr,
        .modules = inputs,
        .test_mode = test_mode,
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

fn ccArgs(
    alloc: std.mem.Allocator,
    zig: []const u8,
    optimize: Optimize,
    runtime_dir: []const u8,
    c_path: []const u8,
    out_path: []const u8,
    link_mode: LinkMode,
    ablate_checks: bool,
) ![][]const u8 {
    var args = std.ArrayList([]const u8).init(alloc);
    try args.append(zig);
    try args.append("cc");
    if (link_mode == .static) {
        // §1.1(7): self-contained static binaries. musl + -static gives a
        // fully static ELF; on failure we fall back to host dynamic linking.
        try args.append("-target");
        try args.append("x86_64-linux-musl");
        try args.append("-static");
    }
    try args.append("-std=c11");
    if (ablate_checks) {
        // §8.4.2 ablation study only; zrt.h turns checks into identity ops.
        try args.append("-DZRT_ABLATE_CHECKS");
    }
    switch (optimize) {
        .Debug => {
            try args.append("-O0");
            try args.append("-g");
        },
        .ReleaseSafe => try args.append("-O2"),
        .ReleaseFast => {
            try args.append("-O2");
            try args.append("-DNDEBUG");
        },
    }
    try args.append("-Wall");
    try args.append("-Wextra");
    try args.append("-I");
    try args.append(runtime_dir);
    try args.append(c_path);
    try args.append(try std.fmt.allocPrint(alloc, "{s}/zrt.c", .{runtime_dir}));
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

/// Build `opts.input`, return the path of the produced binary.
/// Diagnostics are rendered to stderr; returns error.CompileFailed on failure.
pub fn build(alloc: std.mem.Allocator, opts: BuildOptions) ![]const u8 {
    _ = opts.run_args;
    const root = try findRoot(alloc);
    const runtime_dir = try findRuntimeDir(alloc, root);
    const zig = try findZig(alloc, root);
    const compiled = try compileUnit(alloc, root, opts.input);
    // §5.4.1: reject over-budget monomorphization before emitting any C.
    try enforceMonomorphBudget(alloc, compiled, opts);

    const stem = moduleNameFromPath(alloc, opts.input) catch "main";
    std.fs.cwd().makePath("build") catch {};
    const c_path = try std.fmt.allocPrint(alloc, "build/{s}.c", .{stem});
    const out_path = if (opts.output) |o| o else try std.fmt.allocPrint(alloc, "build/{s}", .{stem});
    var stats = codegen.CheckStats{};
    const stats_ptr: ?*codegen.CheckStats = if (opts.stats) &stats else null;
    if (opts.test_mode) {
        // Test binaries get their own name so `z test` can run many files
        // without clobbering a user build.
        const test_out = if (opts.output) |o| o else try std.fmt.allocPrint(alloc, "build/{s}_test", .{stem});
        return buildWith(alloc, opts, compiled, zig, runtime_dir, c_path, test_out, stem, stats_ptr, &stats);
    }
    return buildWith(alloc, opts, compiled, zig, runtime_dir, c_path, out_path, stem, stats_ptr, &stats);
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
    stats_ptr: ?*codegen.CheckStats,
    stats: *codegen.CheckStats,
) ![]const u8 {
    const c_source = try emitC(alloc, compiled, opts.test_mode, stats_ptr);
    const c_lines = std.mem.count(u8, c_source, "\n");
    writeFileAny(c_path, c_source) catch |e| {
        std.debug.print("z: cannot write generated C to '{s}': {s}\n", .{ c_path, @errorName(e) });
        return error.CompileFailed;
    };
    var built = try runZigCc(alloc, try ccArgs(alloc, zig, opts.optimize, runtime_dir, c_path, out_path, .static, opts.ablate_checks), true);
    if (!built) {
        std.debug.print("z: note: static link unavailable, falling back to a dynamically linked binary\n", .{});
        built = try runZigCc(alloc, try ccArgs(alloc, zig, opts.optimize, runtime_dir, c_path, out_path, .dynamic, opts.ablate_checks), false);
    }
    if (!built) {
        std.debug.print("z: C compilation failed; generated C kept at '{s}' for inspection\n", .{c_path});
        return error.CompileFailed;
    }
    if (opts.stats) {
        std.io.getStdOut().writer().print(
            "checks: emitted={d} eliminated={d} (iter={d},const={d},merge={d},dup={d})\n",
            .{ stats.emitted, stats.eliminated, stats.iter, stats.const_, stats.merge, stats.dup },
        ) catch {};
        std.io.getStdOut().writer().print("C lines: {d}\n", .{c_lines}) catch {};
        std.io.getStdOut().writer().print("C bytes: {d}\n", .{c_source.len}) catch {};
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
    _ = stem;
    return out_path;
}

/// Parse + check only; no C, no binary.
pub fn check(alloc: std.mem.Allocator, input: []const u8) !void {
    const root = try findRoot(alloc);
    _ = try compileUnit(alloc, root, input);
}

/// Parse + check, then emit lint warnings (L0001..L0003). Warnings do not fail.
pub fn lint(alloc: std.mem.Allocator, input: []const u8) !void {
    const root = try findRoot(alloc);
    const compiled = try compileUnit(alloc, root, input);
    var total: usize = 0;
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

fn lintModule(alloc: std.mem.Allocator, bag: *diag.DiagBag, m: *Module) void {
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
                if (!isNameUsedMoreThanOnce(alloc, m.src.text, x.name)) {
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
    const args = try ccArgs(alloc, zig, .ReleaseSafe, "runtime", "build/a.c", "build/a", .static, false);
    var saw_std = false;
    var saw_runtime = false;
    var saw_static = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-std=c11")) saw_std = true;
        if (std.mem.endsWith(u8, a, "zrt.c")) saw_runtime = true;
        if (std.mem.eql(u8, a, "-static")) saw_static = true;
    }
    try std.testing.expect(saw_std);
    try std.testing.expect(saw_runtime);
    try std.testing.expect(saw_static);
    // §8.4.2 ablation: `--ablate-checks` must reach zig cc as a -D flag.
    const ablated = try ccArgs(alloc, zig, .ReleaseSafe, "runtime", "build/a.c", "build/a", .static, true);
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
        zig,     "cc", "-std=c11", "-O1", "-DZRT_ABLATE_CHECKS",
        "-I",    runtime_dir, probe_path, try std.fmt.allocPrint(alloc, "{s}/zrt.c", .{runtime_dir}),
        "-o",    exe_path,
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
