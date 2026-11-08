//! `z` — the Z language toolchain CLI.
//!
//! Subcommands (spec §17.1):
//!   z check   type-check a compilation unit                     [v1 MUST]
//!   z build   AOT build a self-contained binary                 [v1 MUST]
//!   z run     build & run                                        [v1 MUST]
//!   z test    run `#[test]` functions                            [v1 MUST]
//!   z fmt     format .z / .zui / .ztheme / z.pkg                 [v1 MUST]
//!   z lint    static checks                                      [v1 MUST]
//!   z new     project scaffolding                                [v1 MUST]
//!   z ui      .zui compile-time transforms (dump / fmt / emit-z) [§11.1.7]
//!   z version / z help
//!
//! OWNER: Lead. The implementation of the pipeline lives in `pipeline.zig`
//! (backend teammate); this file only does argument parsing and process
//! lifecycle so that the CLI surface stays stable.

const std = @import("std");
const pipeline = @import("pipeline.zig");
const fmt = @import("fmt.zig");
const zui = @import("zui.zig");
const pkg = @import("pkg.zig");
const doc = @import("doc.zig");
const fix = @import("fix.zig");

pub const version = "0.1.0";
pub const edition = "z2026";
pub const toolchain_zig = "0.14.1";

const usage_text =
    \\Z language toolchain (z 0.1.0, edition z2026)
    \\
    \\USAGE:
    \\    z <command> [options] [files...]
    \\
    \\COMMANDS:
    \\    new <name>            scaffold a new Z project
    \\    check <file.z>        type-check without producing a binary
    \\    build <file.z>        compile to a self-contained binary
    \\    run <file.z> [-- args]  build and run
    \\    test [opts] [path]    run #[test] functions (file or directory)
    \\      --bench             run #[bench] functions (timed)
    \\      --filter <substr>   only run functions whose name contains substr
    \\      --iters <N>         bench iterations (default 1000)
    \\      --fuzz              only run #[fuzz] functions (256 random inputs)
    \\      --diff              only run #[diff_test] functions (vs foo_ref)
    \\      --seed <N>          deterministic PRNG seed for fuzz/diff
    \\    z bench [opts] [path] run #[bench] functions (same opts as z test)
    \\    fmt [--check] [path]  format .z/.zui sources
    \\    lint [path]           static analysis (nesting, error handling, ...)
    \\    bench [opts] [path]   run #[bench] functions (M3-1)
    \\    doc [--out DIR] [P]   generate Markdown API docs (M3-1)
    \\    fix --edition <e>     migrate project to an edition (M3-1)
    \\    pkg <cmd>             package manager (add/remove/update/list/verify/audit/sbom)
    \\    ui <dump|emit-z> <file.zui>  inspect .zui compile-time transforms
    \\    version               print toolchain version info
    \\    help                  show this help
    \\
    \\OPTIONS:
    \\    -o, --output <path>   output binary path (build)
    \\    -O <mode>             Debug | ReleaseSafe (default) | ReleaseFast
    \\    --stats               print check-elimination / monomorphization statistics
    \\    --monomorph-budget N  max monomorphized instances (default: z.pkg or 256)
    \\    --ablate-checks       benchmark-only ablation (never ship)
    \\    --emit-c              keep and print the generated C file
    \\    --keep-c              keep the generated C file next to the binary
    \\    -g, --debug-info      emit DWARF v5 debug info (release builds)
    \\
;

pub fn main() void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const args = std.process.argsAlloc(alloc) catch {
        std.debug.print("z: out of memory reading arguments\n", .{});
        std.process.exit(2);
    };
    const code = run(alloc, args[1..]) catch |e| {
        std.debug.print("z: {s}\n", .{@errorName(e)});
        std.process.exit(2);
    };
    std.process.exit(code);
}

fn run(alloc: std.mem.Allocator, args: []const []const u8) !u8 {
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();

    if (args.len == 0) {
        try stdout.writeAll(usage_text);
        return 2;
    }
    const cmd = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try stdout.writeAll(usage_text);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        // §16.3.2: version, build mode, target triple and source commit.
        try stdout.print("z {s} (edition {s}, toolchain Zig {s})\n", .{ version, edition, toolchain_zig });
        try stdout.print("target: {s}-{s}\n", .{ @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag) });
        try stdout.print("build: {s}\n", .{@tagName(@import("builtin").mode)});
        return 0;
    }

    if (std.mem.eql(u8, cmd, "new")) {
        if (rest.len < 1) {
            try stderr.writeAll("z new: missing project name\n");
            return 2;
        }
        return cmdNew(alloc, rest[0], stdout, stderr) catch |e| {
            try stderr.print("z new: {s}\n", .{@errorName(e)});
            return 1;
        };
    }

    if (std.mem.eql(u8, cmd, "check")) {
        if (rest.len < 1) {
            try stderr.writeAll("z check: missing input file\n");
            return 2;
        }
        pipeline.check(alloc, rest[0]) catch |e| {
            if (e == error.CompileFailed) return 1;
            try stderr.print("z check: {s}\n", .{@errorName(e)});
            return 2;
        };
        try stdout.print("check: ok ({s})\n", .{rest[0]});
        return 0;
    }

    if (std.mem.eql(u8, cmd, "build")) {
        var opts = pipeline.BuildOptions{ .input = "" };
        var have_input = false;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) {
                i += 1;
                if (i >= rest.len) {
                    try stderr.writeAll("z build: -o requires a path\n");
                    return 2;
                }
                opts.output = rest[i];
            } else if (std.mem.eql(u8, a, "-O")) {
                i += 1;
                if (i >= rest.len) {
                    try stderr.writeAll("z build: -O requires a mode\n");
                    return 2;
                }
                opts.optimize = std.meta.stringToEnum(pipeline.Optimize, rest[i]) orelse {
                    try stderr.print("z build: unknown optimize mode '{s}'\n", .{rest[i]});
                    return 2;
                };
            } else if (std.mem.eql(u8, a, "--emit-c")) {
                opts.emit_c = true;
            } else if (std.mem.eql(u8, a, "--keep-c")) {
                opts.keep_c = true;
            } else if (std.mem.eql(u8, a, "--stats")) {
                opts.stats = true;
            } else if (std.mem.eql(u8, a, "-g") or std.mem.eql(u8, a, "--debug-info")) {
                // §17.2(1): emit DWARF v5 debug info in release builds.
                opts.debug_info = true;
            } else if (std.mem.eql(u8, a, "--monomorph-budget")) {
                i += 1;
                if (i >= rest.len) {
                    try stderr.writeAll("z build: --monomorph-budget requires a number\n");
                    return 2;
                }
                opts.monomorph_budget = std.fmt.parseInt(u32, rest[i], 10) catch {
                    try stderr.print("z build: invalid monomorph budget '{s}'\n", .{rest[i]});
                    return 2;
                };
            } else if (std.mem.eql(u8, a, "--ablate-checks")) {
                // §8.4.2 ablation study ONLY: disables runtime safety checks to
                // measure overhead. Never use for release builds (§8.4.4).
                opts.ablate_checks = true;
                try stderr.writeAll("z build: WARNING: --ablate-checks is a benchmark-only ablation mode; " ++
                    "never ship binaries built with it (spec §8.4.4).\n");
            } else if (std.mem.eql(u8, a, "--release-safe")) {
                opts.optimize = .ReleaseSafe;
            } else if (std.mem.eql(u8, a, "--release-fast")) {
                opts.optimize = .ReleaseFast;
            } else if (a.len > 0 and a[0] != '-') {
                opts.input = a;
                have_input = true;
            } else {
                try stderr.print("z build: unknown option '{s}'\n", .{a});
                return 2;
            }
        }
        if (!have_input) {
            try stderr.writeAll("z build: missing input file\n");
            return 2;
        }
        const out = pipeline.build(alloc, opts) catch |e| {
            if (e == error.CompileFailed) return 1;
            try stderr.print("z build: {s}\n", .{@errorName(e)});
            return 2;
        };
        if (opts.emit_c) {
            // pipeline already printed the C path
        }
        try stdout.print("build: {s}\n", .{out});
        return 0;
    }

    if (std.mem.eql(u8, cmd, "run")) {
        if (rest.len < 1) {
            try stderr.writeAll("z run: missing input file\n");
            return 2;
        }
        var input: []const u8 = "";
        var run_args = std.ArrayList([]const u8).init(alloc);
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--")) {
                i += 1;
                while (i < rest.len) : (i += 1) try run_args.append(rest[i]);
                break;
            }
            if (input.len == 0) input = rest[i] else try run_args.append(rest[i]);
        }
        const bin = pipeline.build(alloc, .{ .input = input, .optimize = .Debug, .run_args = run_args.items }) catch |e| {
            if (e == error.CompileFailed) return 1;
            try stderr.print("z run: {s}\n", .{@errorName(e)});
            return 2;
        };
        return execBinary(alloc, bin, run_args.items, stdout, stderr);
    }

    if (std.mem.eql(u8, cmd, "test")) {
        var target: []const u8 = "tests";
        var filter: ?[]const u8 = null;
        var bench = false;
        var iters: u32 = 1000;
        var fuzz = false;
        var diff = false;
        var seed: u64 = 0;
        var ai: usize = 0;
        while (ai < rest.len) : (ai += 1) {
            const a = rest[ai];
            if (std.mem.eql(u8, a, "--bench")) {
                bench = true;
            } else if (std.mem.eql(u8, a, "--fuzz")) {
                fuzz = true;
            } else if (std.mem.eql(u8, a, "--diff")) {
                diff = true;
            } else if (std.mem.eql(u8, a, "--seed")) {
                ai += 1;
                if (ai >= rest.len) {
                    try stderr.writeAll("z test: --seed requires a number\n");
                    return 2;
                }
                seed = std.fmt.parseInt(u64, rest[ai], 10) catch {
                    try stderr.print("z test: invalid --seed value '{s}'\n", .{rest[ai]});
                    return 2;
                };
            } else if (std.mem.eql(u8, a, "--filter")) {
                ai += 1;
                if (ai >= rest.len) {
                    try stderr.writeAll("z test: --filter requires a substring\n");
                    return 2;
                }
                filter = rest[ai];
            } else if (std.mem.eql(u8, a, "--iters")) {
                ai += 1;
                if (ai >= rest.len) {
                    try stderr.writeAll("z test: --iters requires a number\n");
                    return 2;
                }
                iters = std.fmt.parseInt(u32, rest[ai], 10) catch {
                    try stderr.print("z test: invalid --iters value '{s}'\n", .{rest[ai]});
                    return 2;
                };
            } else if (a.len > 0 and a[0] == '-') {
                try stderr.print("z test: unknown option '{s}'\n", .{a});
                return 2;
            } else {
                target = a;
            }
        }
        return cmdTest(alloc, target, .{ .filter = filter, .bench = bench, .iters = iters, .fuzz = fuzz, .diff = diff, .seed = seed }, stdout, stderr);
    }

    if (std.mem.eql(u8, cmd, "bench")) {
        // M3-1 (§17.1): `z bench` = bench-mode test runner (same options).
        var target: []const u8 = "tests";
        var filter: ?[]const u8 = null;
        var iters: u32 = 1000;
        var bi: usize = 0;
        while (bi < rest.len) : (bi += 1) {
            const a = rest[bi];
            if (std.mem.eql(u8, a, "--filter")) {
                bi += 1;
                if (bi >= rest.len) {
                    try stderr.writeAll("z bench: --filter requires a substring\n");
                    return 2;
                }
                filter = rest[bi];
            } else if (std.mem.eql(u8, a, "--iters")) {
                bi += 1;
                if (bi >= rest.len) {
                    try stderr.writeAll("z bench: --iters requires a number\n");
                    return 2;
                }
                iters = std.fmt.parseInt(u32, rest[bi], 10) catch {
                    try stderr.print("z bench: invalid --iters value '{s}'\n", .{rest[bi]});
                    return 2;
                };
            } else if (a.len > 0 and a[0] == '-') {
                try stderr.print("z bench: unknown option '{s}'\n", .{a});
                return 2;
            } else {
                target = a;
            }
        }
        return cmdTest(alloc, target, .{ .filter = filter, .bench = true, .iters = iters }, stdout, stderr);
    }

    if (std.mem.eql(u8, cmd, "fmt")) {
        var check_only = false;
        var paths = std.ArrayList([]const u8).init(alloc);
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--check")) {
                check_only = true;
            } else if (a.len > 0 and a[0] == '-') {
                try stderr.print("z fmt: unknown option '{s}'\n", .{a});
                return 2;
            } else {
                try paths.append(a);
            }
        }
        if (paths.items.len == 0) {
            try stderr.writeAll("z fmt: missing path\n");
            return 2;
        }
        var changed: usize = 0;
        var fmt_files = std.ArrayList([]const u8).init(alloc);
        for (paths.items) |p| {
            try collectSourceFiles(alloc, p, &fmt_files);
        }
        if (fmt_files.items.len == 0) {
            try stderr.writeAll("z fmt: no .z/.zui files found\n");
            return 2;
        }
        for (fmt_files.items) |p| {
            changed += cmdFmtFile(alloc, p, check_only, stdout, stderr) catch |e| {
                try stderr.print("z fmt: {s}: {s}\n", .{ p, @errorName(e) });
                return 2;
            };
        }
        if (check_only and changed > 0) {
            try stderr.print("z fmt: {d} file(s) would be reformatted\n", .{changed});
            return 1;
        }
        return 0;
    }

    if (std.mem.eql(u8, cmd, "lint")) {
        if (rest.len < 1) {
            try stderr.writeAll("z lint: missing input file\n");
            return 2;
        }
        pipeline.lint(alloc, rest[0]) catch |e| {
            if (e == error.CompileFailed) return 1;
            try stderr.print("z lint: {s}\n", .{@errorName(e)});
            return 2;
        };
        return 0;
    }

    if (std.mem.eql(u8, cmd, "doc")) {
        return doc.run(alloc, rest, stdout, stderr) catch |e| {
            try stderr.print("z doc: {s}\n", .{@errorName(e)});
            return 1;
        };
    }

    if (std.mem.eql(u8, cmd, "fix")) {
        return fix.run(alloc, rest, stdout, stderr) catch |e| {
            try stderr.print("z fix: {s}\n", .{@errorName(e)});
            return 1;
        };
    }

    if (std.mem.eql(u8, cmd, "pkg")) {
        return pkg.run(alloc, rest, stdout, stderr) catch |e| {
            try stderr.print("z pkg: {s}\n", .{@errorName(e)});
            return 2;
        };
    }

    if (std.mem.eql(u8, cmd, "ui")) {
        if (rest.len < 2) {
            try stderr.writeAll("z ui: usage: z ui <dump|emit-z> <file.zui>\n");
            return 2;
        }
        return cmdUi(alloc, rest[0], rest[1], stdout, stderr);
    }

    try stderr.print("z: unknown command '{s}' (try `z help`)\n", .{cmd});
    return 2;
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

fn execBinary(
    alloc: std.mem.Allocator,
    bin: []const u8,
    args: []const []const u8,
    stdout: anytype,
    stderr: anytype,
) !u8 {
    var argv = std.ArrayList([]const u8).init(alloc);
    try argv.append(bin);
    for (args) |a| try argv.append(a);
    const res = std.process.Child.run(.{
        .allocator = alloc,
        .argv = argv.items,
        .max_output_bytes = 64 * 1024 * 1024,
    }) catch |e| {
        try stderr.print("z run: could not execute {s}: {s}\n", .{ bin, @errorName(e) });
        return 2;
    };
    try stdout.writeAll(res.stdout);
    try stderr.writeAll(res.stderr);
    return switch (res.term) {
        .Exited => |c| @intCast(c),
        else => 1,
    };
}

/// Recursively collect .z / .zui files under `path` (or just `path` itself).
fn collectSourceFiles(alloc: std.mem.Allocator, path: []const u8, out: *std.ArrayList([]const u8)) !void {
    const stat = std.fs.cwd().statFile(path) catch {
        return;
    };
    if (stat.kind != .directory) {
        try out.append(path);
        return;
    }
    var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        const is_z = std.mem.endsWith(u8, entry.path, ".z") or std.mem.endsWith(u8, entry.path, ".zui");
        const is_cfg = std.mem.endsWith(u8, entry.path, ".ztheme") or std.mem.eql(u8, entry.path, "z.pkg");
        if (!is_z and !is_cfg) continue;
        if (std.mem.startsWith(u8, entry.path, "zig-out") or
            std.mem.startsWith(u8, entry.path, ".zig-cache") or
            std.mem.startsWith(u8, entry.path, ".cache") or
            std.mem.startsWith(u8, entry.path, ".toolchain") or
            std.mem.startsWith(u8, entry.path, ".git") or
            std.mem.startsWith(u8, entry.path, "tests/tmp") or
            std.mem.startsWith(u8, entry.path, "build/")) continue;
        try out.append(try std.fmt.allocPrint(alloc, "{s}/{s}", .{ path, entry.path }));
    }
}

fn cmdFmtFile(alloc: std.mem.Allocator, path: []const u8, check_only: bool, stdout: anytype, stderr: anytype) !usize {
    const source = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch |e| {
        try stderr.print("z fmt: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        return 0;
    };
    const formatted = if (fmt.isUiPath(path))
        try fmt.formatUiSource(alloc, path, source)
    else
        try fmt.formatSource(alloc, path, source);
    if (std.mem.eql(u8, formatted, source)) return 0;
    if (check_only) {
        try stdout.print("would reformat: {s}\n", .{path});
        return 1;
    }
    var file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(formatted);
    try stdout.print("reformatted: {s}\n", .{path});
    return 1;
}

const TestOpts = struct {
    filter: ?[]const u8 = null,
    bench: bool = false,
    iters: u32 = 1000,
    fuzz: bool = false,
    diff: bool = false,
    seed: u64 = 0,
};

fn cmdTest(alloc: std.mem.Allocator, target: []const u8, opts: TestOpts, stdout: anytype, stderr: anytype) !u8 {
    var files = std.ArrayList([]const u8).init(alloc);
    const stat = std.fs.cwd().statFile(target) catch {
        try stderr.print("z test: no such path '{s}'\n", .{target});
        return 2;
    };
    if (stat.kind == .directory) {
        var dir = try std.fs.cwd().openDir(target, .{ .iterate = true });
        defer dir.close();
        var walker = try dir.walk(alloc);
        defer walker.deinit();
        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".z")) continue;
            try files.append(try std.fmt.allocPrint(alloc, "{s}/{s}", .{ target, entry.path }));
        }
    } else {
        try files.append(target);
    }
    if (files.items.len == 0) {
        try stderr.print("z test: no .z files under '{s}'\n", .{target});
        return 2;
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var failed: usize = 0;
    var passed: usize = 0;
    for (files.items) |f| {
        const bin = pipeline.build(alloc, .{
            .input = f,
            .optimize = .Debug,
            .test_mode = true,
            .test_filter = opts.filter,
            .test_bench = opts.bench,
            .test_iters = opts.iters,
            .test_fuzz = opts.fuzz,
            .test_diff = opts.diff,
            .test_seed = opts.seed,
        }) catch |e| {
            if (e != error.CompileFailed) {
                try stderr.print("z test: {s}: {s}\n", .{ f, @errorName(e) });
            }
            failed += 1;
            continue;
        };
        const rc = try execBinary(alloc, bin, &.{}, stdout, stderr);
        if (rc == 0) {
            passed += 1;
            if (!opts.bench) try stdout.print("ok   {s}\n", .{f});
        } else {
            failed += 1;
            try stdout.print("FAIL {s} (exit {d})\n", .{ f, rc });
        }
    }
    if (failed == 0) {
        if (opts.bench) {
            try stdout.print("bench: {d} passed\n", .{passed});
        } else {
            try stdout.print("test: {d} passed\n", .{passed});
        }
        return 0;
    }
    try stderr.print("{s}: {d} passed, {d} failed\n", .{ if (opts.bench) "bench" else "test", passed, failed });
    return 1;
}

fn cmdUi(alloc: std.mem.Allocator, what: []const u8, path: []const u8, stdout: anytype, stderr: anytype) !u8 {
    const source = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch |e| {
        try stderr.print("z ui: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        return 2;
    };
    if (std.mem.eql(u8, what, "dump")) {
        zui.dump(alloc, path, source, stdout) catch |e| {
            try stderr.print("z ui: {s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, what, "emit-z")) {
        const z = zui.emitZ(alloc, path, source) catch |e| {
            try stderr.print("z ui: {s}\n", .{@errorName(e)});
            return 1;
        };
        try stdout.writeAll(z);
        return 0;
    }
    try stderr.print("z ui: unknown action '{s}'\n", .{what});
    return 2;
}

fn cmdNew(alloc: std.mem.Allocator, name: []const u8, stdout: anytype, stderr: anytype) !u8 {
    if (name.len == 0 or name[0] == '-') {
        try stderr.writeAll("z new: invalid project name\n");
        return 2;
    }
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) {
            try stderr.print("z new: invalid project name '{s}' (use [a-z0-9-_])\n", .{name});
            return 2;
        }
    }
    const manifest = try std.fmt.allocPrint(alloc,
        \\# Z package manifest (§13.1)
        \\[package]
        \\name = "{s}"
        \\version = "0.1.0"
        \\edition = "z2026"
        \\description = "A Z language project"
        \\
        \\[dependencies]
        \\
    , .{name});
    const main_z =
        \\module main;
        \\
        \\import std.io;
        \\
        \\fn main() -> !void {
        \\    io.println("hello from Z");
        \\}
        \\
    ;
    const readme = try std.fmt.allocPrint(alloc,
        \\# {s}
        \\
        \\Created with `z new`.
        \\
        \\    z run src/main.z
        \\
    , .{name});

    std.fs.cwd().makePath(name) catch |e| {
        try stderr.print("z new: cannot create '{s}': {s}\n", .{ name, @errorName(e) });
        return 1;
    };
    try std.fs.cwd().makePath(try std.fmt.allocPrint(alloc, "{s}/src", .{name}));
    try std.fs.cwd().writeFile(.{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/z.pkg", .{name}), .data = manifest });
    try std.fs.cwd().writeFile(.{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/README.md", .{name}), .data = readme });
    try std.fs.cwd().writeFile(.{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/src/main.z", .{name}), .data = main_z });
    try stdout.print("created project '{s}'\n", .{name});
    return 0;
}

test "version constants" {
    try std.testing.expect(version.len > 0);
    try std.testing.expectEqualStrings("z2026", edition);
}
