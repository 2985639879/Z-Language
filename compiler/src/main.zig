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
const coverage = @import("coverage.zig");
const edition_mod = @import("edition.zig");
const self_mod = @import("self.zig");
const lsp_cli = @import("lsp/main.zig");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");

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
    \\      --parallel          build and run test files in parallel
    \\      --jobs <N>          parallel worker count (default cpu cores, max 8)
    \\      --fail-fast         stop launching new files after the first failure
    \\    z bench [opts] [path] run #[bench] functions (same opts as z test)
    \\    fmt [--check] [path]  format .z/.zui sources
    \\    lint [path]           static analysis (nesting, error handling, ...)
    \\    bench [opts] [path]   run #[bench] functions (M3-1)
    \\    doc [--out DIR] [P]   generate Markdown API docs (M3-1)
    \\    fix --edition <e>     migrate project to an edition (M3-1)
    \\    self <version|info|where|check>  toolchain self-management (M3-10)
    \\    coverage <report|clean>  coverage report (lcov) / clean data (M3-4)
    \\    pkg <cmd>             package manager (add/remove/update/list/verify/audit/sbom)
    \\    lsp [--root DIR]       Language Server Protocol server on stdio
    \\    lex [--tokens] [--lexer=zig|self] <file...>  token stats / token stream
    \\                          (--lexer=zig = reference lexer, default; --lexer=self = std/selflex.z)
    \\    ast [--stmts] [--parser=zig|self] <file...>  parser dump (declarations / statements+exprs)
    \\                          (--parser=zig = reference parser, default; --parser=self =
    \\                           std/selfparse.z, which refuses to print any unverified dump)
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
    \\    --cc=self             compile through the Z-written backend (no C, no zig cc)
    \\    --deny-selfcheck      with --cc=self: make Z front-end self-check findings fatal
    \\    --coverage            function-level coverage instrumentation (build/test)
    \\    --edition <e>         language edition override (z2026|z2028)
    \\    -g, --debug-info      emit DWARF v5 debug info (release builds)
    \\    --target <triple>     build/check target (x86_64-linux-musl|x86_64-linux-gnu|aarch64-linux-musl)
    \\    --timing [--json]     print per-phase build timings (stderr; JSON one line)
    \\  z profile <file>        build with phase timings (alias of --timing)
    \\  z repl                  minimal definition/statement REPL (accumulates and replays)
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

/// Compact "shape" of an AST type reference, used by `z ast` (self-hosting parity oracle).
fn shapeOfType(alloc: std.mem.Allocator, t: *const ast.TypeRef) ![]const u8 {
    return switch (t.*) {
        .named => |n| blk: {
            if (n.args.len == 0) break :blk try std.fmt.allocPrint(alloc, "named:{s}", .{n.name});
            var buf = std.ArrayList(u8).init(alloc);
            const w = buf.writer();
            try w.print("named:{s}<", .{n.name});
            for (n.args, 0..) |a, i| {
                if (i > 0) try w.writeAll(",");
                try w.writeAll(try shapeOfType(alloc, a));
            }
            try w.writeAll(">");
            break :blk try buf.toOwnedSlice();
        },
        .int_lit => |v| try std.fmt.allocPrint(alloc, "int:{d}", .{v}),
        .array_param => |a| try std.fmt.allocPrint(alloc, "arrayparam:{s}:{s}", .{ a.name, try shapeOfType(alloc, a.elem) }),
        .slice => |e| try std.fmt.allocPrint(alloc, "slice:{s}", .{try shapeOfType(alloc, e)}),
        .many_ptr => |e| try std.fmt.allocPrint(alloc, "manyptr:{s}", .{try shapeOfType(alloc, e)}),
        .array => |a| try std.fmt.allocPrint(alloc, "array:{d}:{s}", .{ a.len, try shapeOfType(alloc, a.elem) }),
        .inferred_array => |e| try std.fmt.allocPrint(alloc, "inferred:{s}", .{try shapeOfType(alloc, e)}),
        .optional => |e| try std.fmt.allocPrint(alloc, "optional:{s}", .{try shapeOfType(alloc, e)}),
        .error_union => |e| try std.fmt.allocPrint(alloc, "errorunion:{s}", .{try shapeOfType(alloc, e)}),
        .error_set_union => |e| try std.fmt.allocPrint(alloc, "errorset:{s}:{s}", .{ e.set, try shapeOfType(alloc, e.payload) }),
        .ptr => |p2| try std.fmt.allocPrint(alloc, "ptr:{s}:{s}", .{ if (p2.mutable) "mut" else "const", try shapeOfType(alloc, p2.child) }),
        .raw_ptr => |p2| try std.fmt.allocPrint(alloc, "rawptr:{s}:{s}", .{ if (p2.mutable) "mut" else "const", try shapeOfType(alloc, p2.child) }),
        .func => |f| blk: {
            var buf = std.ArrayList(u8).init(alloc);
            const w = buf.writer();
            try w.print("func/{d}", .{f.params.len});
            if (f.ret) |r| try w.print("->{s}", .{try shapeOfType(alloc, r)});
            break :blk try buf.toOwnedSlice();
        },
    };
}

fn countItems(file: *const ast.File, tag: std.meta.Tag(ast.Item)) usize {
    var n: usize = 0;
    for (file.items) |it| {
        if (std.meta.activeTag(it) == tag) n += 1;
    }
    return n;
}

fn dumpAstFile(alloc: std.mem.Allocator, writer: anytype, path: []const u8, file: *const ast.File) !void {
    try writer.print("{s} module={s} unsafe={d} imports={d} fns={d} structs={d} enums={d} consts={d} ifaces={d} impls={d} errsets={d}\n", .{
        path,                              file.module,                    @as(u8, if (file.is_unsafe) 1 else 0), file.imports.len,
        countItems(file, .fn_decl),        countItems(file, .struct_decl), countItems(file, .enum_decl),          countItems(file, .const_decl),
        countItems(file, .interface_decl), countItems(file, .impl_decl),   countItems(file, .error_set_decl),
    });
    for (file.imports) |im| {
        try writer.print("{s} import {s} as {s}\n", .{ path, im.module, im.alias orelse "-" });
    }
    for (file.items) |it| {
        switch (it) {
            .fn_decl => |f| {
                try writer.print("{s} fn {s} params={d} ret=", .{ path, f.name, f.params.len });
                if (f.ret) |r| {
                    try writer.writeAll(try shapeOfType(alloc, r));
                } else {
                    try writer.writeAll("-");
                }
                try writer.writeAll("\n");
            },
            .struct_decl => |st| {
                try writer.print("{s} struct {s} fields={d}", .{ path, st.name, st.fields.len });
                for (st.fields) |fl| {
                    try writer.print(" {s}:{s}", .{ fl.name, try shapeOfType(alloc, fl.ty) });
                }
                try writer.writeAll("\n");
            },
            .enum_decl => |e| {
                try writer.print("{s} enum {s} variants={d}", .{ path, e.name, e.variants.len });
                for (e.variants) |v| try writer.print(" {s}", .{v.name});
                try writer.writeAll("\n");
            },
            .const_decl => |c| {
                try writer.print("{s} const {s} type={s}\n", .{ path, c.name, if (c.ty) |t| try shapeOfType(alloc, t) else "-" });
            },
            else => {},
        }
    }
}


// ---------------------------------------------------------------------------
// Stage B3 oracle: canonical statement/expression dump (`z ast --stmts <file>`).
// The Z-written parser must reproduce this text exactly.
// ---------------------------------------------------------------------------

fn dumpStmt(alloc: std.mem.Allocator, w: anytype, depth: usize, st: *const ast.Stmt) anyerror!void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try w.writeAll("  ");
    switch (st.*) {
        .let_decl => |x| {
            try w.print("let {s} {s} {s} ", .{ x.name, if (x.is_var) "var" else "cst", if (x.ty) |t| try shapeOfType(alloc, t) else "-" });
            if (x.init) |e| try dumpExpr(alloc, w, e) else try w.writeAll("-");
            try w.writeAll("\n");
        },
        .expr_stmt => |x| {
            try w.writeAll("expr ");
            try dumpExpr(alloc, w, x.expr);
            try w.writeAll("\n");
        },
        .assign => |x| {
            try w.print("assign {s} ", .{@tagName(x.op)});
            try dumpExpr(alloc, w, x.target);
            try w.writeAll(" ");
            try dumpExpr(alloc, w, x.value);
            try w.writeAll("\n");
        },
        .return_stmt => |x| {
            try w.writeAll("return ");
            if (x.value) |e| try dumpExpr(alloc, w, e) else try w.writeAll("-");
            try w.writeAll("\n");
        },
        .break_stmt => try w.writeAll("break\n"),
        .continue_stmt => try w.writeAll("continue\n"),
        .defer_stmt => |_| try w.writeAll("defer\n"),
        .while_stmt => |x| {
            try w.writeAll("while ");
            try dumpExpr(alloc, w, x.cond);
            try w.writeAll("\n");
        },
        .for_stmt => |x| {
            try w.print("for {s} ", .{x.binding});
            try dumpExpr(alloc, w, x.iter);
            try w.writeAll("\n");
        },
        .block_stmt => try w.writeAll("block\n"),
        .spawn_stmt => |x| {
            try w.print("spawn detach={d} ", .{@as(u8, if (x.detach) 1 else 0)});
            try dumpExpr(alloc, w, x.callee);
            try w.writeAll("\n");
        },
    }
}

fn dumpExpr(alloc: std.mem.Allocator, w: anytype, e: *const ast.Expr) anyerror!void {
    switch (e.*) {
        .int_lit => |x| try w.print("int({s})", .{x.text}),
        .float_lit => |x| try w.print("flt({s})", .{x.text}),
        .string_lit => |x| try w.print("str({d})", .{x.text.len}),
        .char_lit => |x| try w.print("chr({d})", .{x.value}),
        .bool_lit => |x| try w.print("bool({d})", .{@as(u8, if (x.value) 1 else 0)}),
        .null_lit => try w.writeAll("null"),
        .ident => |x| try w.print("id({s})", .{x.name}),
        .self_ref => try w.writeAll("self"),
        .field => |x| {
            try w.writeAll("fl(");
            try dumpExpr(alloc, w, x.obj);
            try w.print(",{s})", .{x.name});
        },
        .index => |x| {
            try w.writeAll("ix(");
            try dumpExpr(alloc, w, x.obj);
            try w.writeAll(",");
            try dumpExpr(alloc, w, x.index);
            try w.writeAll(")");
        },
        .slice_expr => |x| {
            try w.writeAll("sl(");
            try dumpExpr(alloc, w, x.obj);
            try w.writeAll(",");
            if (x.start) |v| try dumpExpr(alloc, w, v) else try w.writeAll("-");
            try w.writeAll(",");
            if (x.end) |v| try dumpExpr(alloc, w, v) else try w.writeAll("-");
            try w.writeAll(")");
        },
        .call => |x| {
            try w.writeAll("call(");
            try dumpExpr(alloc, w, x.callee);
            for (x.args) |a| {
                try w.writeAll(",");
                try dumpExpr(alloc, w, a);
            }
            try w.writeAll(")");
        },
        .unary => |x| {
            try w.print("un({s},", .{@tagName(x.op)});
            try dumpExpr(alloc, w, x.operand);
            try w.writeAll(")");
        },
        .binary => |x| {
            try w.print("bi({s},", .{@tagName(x.op)});
            try dumpExpr(alloc, w, x.lhs);
            try w.writeAll(",");
            try dumpExpr(alloc, w, x.rhs);
            try w.writeAll(")");
        },
        .struct_init => |x| try w.print("st({s},{d})", .{ x.type_name, x.fields.len }),
        .array_lit => |x| try w.print("arr({d})", .{x.elems.len}),
        .enum_lit => |x| try w.print("en({s},{d})", .{ x.name, @as(u8, if (x.payload != null) 1 else 0) }),
        .cast => |x| {
            try w.writeAll("cast(");
            try dumpExpr(alloc, w, x.operand);
            try w.print(",{s})", .{try shapeOfType(alloc, x.ty)});
        },
        .try_expr => |x| {
            try w.writeAll("try(");
            try dumpExpr(alloc, w, x.operand);
            try w.writeAll(")");
        },
        .try_block => |_| try w.writeAll("tryblk"),
        .catch_expr => |x| {
            try w.writeAll("catch(");
            try dumpExpr(alloc, w, x.operand);
            try w.print(",{s},", .{x.binding orelse "-"});
            try dumpExpr(alloc, w, x.handler);
            try w.writeAll(")");
        },
        .orelse_expr => |x| {
            try w.writeAll("orelse(");
            try dumpExpr(alloc, w, x.operand);
            try w.writeAll(",");
            try dumpExpr(alloc, w, x.fallback);
            try w.writeAll(")");
        },
        .unwrap => |x| {
            try w.writeAll("unw(");
            try dumpExpr(alloc, w, x.operand);
            try w.writeAll(")");
        },
        .builtin => |x| {
            try w.print("@{s}(", .{x.name});
            var first = true;
            if (x.type_arg) |t| {
                try w.writeAll(try shapeOfType(alloc, t));
                first = false;
            }
            for (x.args) |a| {
                if (!first) try w.writeAll(",");
                first = false;
                try dumpExpr(alloc, w, a);
            }
            try w.writeAll(")");
        },
        .if_expr => |x| {
            try w.print("if({d},{d})", .{ x.branches.len, if (x.else_block != null) @as(u8, 1) else 0 });
        },
        .match_expr => |x| try w.print("match({d})", .{x.arms.len}),
        .comptime_block => |_| try w.writeAll("ct"),
        .block => |_| try w.writeAll("blk"),
        .unsafe_block => |_| try w.writeAll("uns"),
        .scope_block => |_| try w.writeAll("scp"),
    }
}

fn dumpBodies(alloc: std.mem.Allocator, w: anytype, path: []const u8, file: *const ast.File) !void {
    for (file.items) |it| {
        switch (it) {
            .fn_decl => |f| {
                if (f.body) |b| {
                    try w.print("{s} body {s} stmts={d}\n", .{ path, f.name, b.stmts.len });
                    for (b.stmts) |st| try dumpStmt(alloc, w, 1, st);
                }
            },
            else => {},
        }
    }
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
        const ed = edition_mod.infer(alloc, ".") catch edition_mod.default_edition;
        try stdout.print("z {s} (edition {s}, toolchain Zig {s})\n", .{ version, edition_mod.name(ed), toolchain_zig });
        try stdout.print("target: {s}-{s}\n", .{ @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag) });
        try stdout.print("build: {s}\n", .{@tagName(@import("builtin").mode)});
        // §16.3.2: source commit hash (best effort; "unknown" outside a git checkout).
        const commit = readGitCommit(alloc) catch "unknown";
        try stdout.print("commit: {s}\n", .{commit});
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
        var input: ?[]const u8 = null;
        var check_target: ?[]const u8 = null;
        var json_out = false;
        var ci: usize = 0;
        while (ci < rest.len) : (ci += 1) {
            const a = rest[ci];
            if (std.mem.eql(u8, a, "--target")) {
                ci += 1;
                if (ci >= rest.len) {
                    try stderr.writeAll("z check: --target requires a triple (x86_64-linux-musl|x86_64-linux-gnu|aarch64-linux-musl)\n");
                    return 2;
                }
                if (!isKnownTarget(rest[ci])) {
                    try stderr.print("z check: unknown target '{s}' (known: x86_64-linux-musl, x86_64-linux-gnu, aarch64-linux-musl, x86_64-windows-gnu)\n", .{rest[ci]});
                    return 2;
                }
                check_target = rest[ci];
            } else if (std.mem.eql(u8, a, "--json")) {
                json_out = true;
            } else if (a.len > 0 and a[0] == '-') {
                try stderr.print("z check: unknown option '{s}'\n", .{a});
                return 2;
            } else if (input == null) {
                input = a;
            } else {
                try stderr.print("z check: unexpected argument '{s}'\n", .{a});
                return 2;
            }
        }
        const check_input = input orelse {
            try stderr.writeAll("z check: missing input file\n");
            return 2;
        };
        // §7.4.2 platform-check matrix: the target triple is validated above;
        // type checking is platform-independent in the current C99 backend.
        if (json_out) {
            // Machine readable diagnostics for editors (`zide` talks to this).
            var buf = std.ArrayList(u8).init(alloc);
            defer buf.deinit();
            const clean = pipeline.checkJson(alloc, check_input, &buf) catch |e| {
                if (e == error.CompileFailed) return 1;
                try stderr.print("z check: {s}\n", .{@errorName(e)});
                return 2;
            };
            try stdout.print("{s}\n", .{buf.items});
            return if (clean) 0 else 1;
        }
        pipeline.check(alloc, check_input) catch |e| {
            if (e == error.CompileFailed) return 1;
            try stderr.print("z check: {s}\n", .{@errorName(e)});
            return 2;
        };
        if (check_target) |t| {
            try stdout.print("check: ok ({s}) [target {s}]\n", .{ check_input, t });
        } else {
            try stdout.print("check: ok ({s})\n", .{check_input});
        }
        return 0;
    }

    if (std.mem.eql(u8, cmd, "build")) {
        var opts = pipeline.BuildOptions{ .input = "" };
        var have_input = false;
        var cli_edition: ?[]const u8 = null;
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
            } else if (std.mem.eql(u8, a, "--cc=self")) {
                // 自举后端：不生成 C、不调用 zig cc
                opts.cc_self = true;
            } else if (std.mem.eql(u8, a, "--deny-selfcheck")) {
                // 与 --cc=self 同一路径：把 Z 写的前端自检 findings 升级为硬失败。
                opts.deny_selfcheck = true;
            } else if (std.mem.eql(u8, a, "--emit-c")) {
                opts.emit_c = true;
            } else if (std.mem.eql(u8, a, "--keep-c")) {
                opts.keep_c = true;
            } else if (std.mem.eql(u8, a, "--stats")) {
                opts.stats = true;
            } else if (std.mem.eql(u8, a, "--coverage")) {
                // §19.1/§19.2: function-level coverage instrumentation.
                opts.coverage = true;
            } else if (std.mem.eql(u8, a, "--edition")) {
                i += 1;
                if (i >= rest.len) {
                    try stderr.writeAll("z build: --edition requires a name (z2026|z2028)\n");
                    return 2;
                }
                _ = edition_mod.parse(rest[i]) catch {
                    try stderr.print("z build: unknown edition '{s}'; known: {s}\n", .{ rest[i], try edition_mod.knownEditionsText(alloc) });
                    return 2;
                };
                cli_edition = rest[i];
            } else if (std.mem.eql(u8, a, "--timing")) {
                opts.timing = true;
            } else if (std.mem.eql(u8, a, "--json")) {
                opts.timing_json = true;
            } else if (std.mem.eql(u8, a, "--target")) {
                i += 1;
                if (i >= rest.len) {
                    try stderr.writeAll("z build: --target requires a triple (x86_64-linux-musl|x86_64-linux-gnu|aarch64-linux-musl)\n");
                    return 2;
                }
                if (!isKnownTarget(rest[i])) {
                    try stderr.print("z build: unknown target '{s}' (known: x86_64-linux-musl, x86_64-linux-gnu, aarch64-linux-musl, x86_64-windows-gnu)\n", .{rest[i]});
                    return 2;
                }
                opts.target = rest[i];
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
        if (opts.deny_selfcheck and !opts.cc_self) {
            // 自检只在自举前端路径上跑；静默忽略一个"严格模式"开关是不诚实的。
            try stderr.writeAll("z build: --deny-selfcheck requires --cc=self (only the self-hosted path runs the Z self-check)\n");
            return 2;
        }
        if (cli_edition) |cli_ed| {
            const cli_val = edition_mod.parse(cli_ed) catch edition_mod.default_edition;
            const manifest_ed = edition_mod.infer(alloc, opts.input) catch edition_mod.default_edition;
            if (try edition_mod.mismatchMessage(alloc, cli_val, manifest_ed)) |w| {
                try stderr.print("{s}\n", .{w});
            }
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
        var run_cc_self = false;
        var run_deny_selfcheck = false;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--")) {
                i += 1;
                while (i < rest.len) : (i += 1) try run_args.append(rest[i]);
                break;
            }
            if (std.mem.eql(u8, rest[i], "--cc=self")) {
                run_cc_self = true;
                continue;
            }
            if (std.mem.eql(u8, rest[i], "--deny-selfcheck")) {
                run_deny_selfcheck = true;
                continue;
            }
            if (input.len == 0) input = rest[i] else try run_args.append(rest[i]);
        }
        if (run_deny_selfcheck and !run_cc_self) {
            try stderr.writeAll("z run: --deny-selfcheck requires --cc=self (only the self-hosted path runs the Z self-check)\n");
            return 2;
        }
        const bin = pipeline.build(alloc, .{
            .input = input,
            .optimize = .Debug,
            .run_args = run_args.items,
            .cc_self = run_cc_self,
            .deny_selfcheck = run_deny_selfcheck,
        }) catch |e| {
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
        var coverage_on = false;
        var parallel_on = false;
        var fail_fast = false;
        var jobs: u32 = 0;
        var positionals = std.ArrayList([]const u8).init(alloc);
        var ai: usize = 0;
        while (ai < rest.len) : (ai += 1) {
            const a = rest[ai];
            if (std.mem.eql(u8, a, "--bench")) {
                bench = true;
            } else if (std.mem.eql(u8, a, "--parallel")) {
                parallel_on = true;
            } else if (std.mem.eql(u8, a, "--fail-fast")) {
                fail_fast = true;
            } else if (std.mem.eql(u8, a, "--jobs")) {
                ai += 1;
                if (ai >= rest.len) {
                    try stderr.writeAll("z test: --jobs requires a number\n");
                    return 2;
                }
                jobs = std.fmt.parseInt(u32, rest[ai], 10) catch {
                    try stderr.print("z test: invalid --jobs value '{s}'\n", .{rest[ai]});
                    return 2;
                };
            } else if (std.mem.eql(u8, a, "--coverage")) {
                coverage_on = true;
            } else if (std.mem.eql(u8, a, "--edition")) {
                ai += 1;
                if (ai >= rest.len) {
                    try stderr.writeAll("z test: --edition requires a name (z2026|z2028)\n");
                    return 2;
                }
                _ = edition_mod.parse(rest[ai]) catch {
                    try stderr.print("z test: unknown edition '{s}'; known: {s}\n", .{ rest[ai], try edition_mod.knownEditionsText(alloc) });
                    return 2;
                };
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
                try positionals.append(a);
            }
        }
        if (positionals.items.len > 0) {
            target = positionals.items[0];
            if (positionals.items.len > 1) {
                return cmdTest(alloc, target, .{
                    .filter = filter,
                    .bench = bench,
                    .iters = iters,
                    .fuzz = fuzz,
                    .diff = diff,
                    .seed = seed,
                    .coverage = coverage_on,
                    .parallel = parallel_on,
                    .jobs = jobs,
                    .fail_fast = fail_fast,
                    .extra_targets = positionals.items[1..],
                }, stdout, stderr);
            }
        }
        return cmdTest(alloc, target, .{ .filter = filter, .bench = bench, .iters = iters, .fuzz = fuzz, .diff = diff, .seed = seed, .coverage = coverage_on, .parallel = parallel_on, .jobs = jobs, .fail_fast = fail_fast }, stdout, stderr);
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

    if (std.mem.eql(u8, cmd, "repl")) {
        return cmdRepl(alloc, stdout, stderr);
    }

    if (std.mem.eql(u8, cmd, "profile")) {
        if (rest.len == 0) {
            try stderr.writeAll("z profile: missing input file\n");
            return 2;
        }
        var popts = pipeline.BuildOptions{ .input = rest[0], .timing = true };
        var pi: usize = 1;
        while (pi < rest.len) : (pi += 1) {
            const a = rest[pi];
            if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) {
                pi += 1;
                if (pi >= rest.len) {
                    try stderr.writeAll("z profile: -o requires a path\n");
                    return 2;
                }
                popts.output = rest[pi];
            } else if (std.mem.eql(u8, a, "-O")) {
                pi += 1;
                if (pi >= rest.len) {
                    try stderr.writeAll("z profile: -O requires a mode\n");
                    return 2;
                }
                popts.optimize = std.meta.stringToEnum(pipeline.Optimize, rest[pi]) orelse {
                    try stderr.print("z profile: unknown optimize mode '{s}'\n", .{rest[pi]});
                    return 2;
                };
            } else if (std.mem.eql(u8, a, "--json")) {
                popts.timing_json = true;
            } else {
                try stderr.print("z profile: unknown option '{s}'\n", .{a});
                return 2;
            }
        }
        const pres = pipeline.buildTimed(alloc, popts) catch |e| {
            if (e == error.CompileFailed) return 1;
            try stderr.print("z profile: {s}\n", .{@errorName(e)});
            return 2;
        };
        try stdout.print("profile: {s}\n", .{pres.path});
        return 0;
    }

    if (std.mem.eql(u8, cmd, "self")) {
        return self_mod.run(alloc, rest, stdout, stderr) catch |e| {
            try stderr.print("z self: {s}\n", .{@errorName(e)});
            return 2;
        };
    }

    if (std.mem.eql(u8, cmd, "coverage")) {
        return coverage.run(alloc, rest, stdout, stderr) catch |e| {
            try stderr.print("z coverage: {s}\n", .{@errorName(e)});
            return 1;
        };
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

    // `z ast [--stmts] [--parser=zig|self] <file...>` — parser dump (self-hosting parity
    // oracles: B2 declarations, B3 statements). Options are parsed (unknown ones are an error,
    // see runAst). `--parser=self` runs the Z-written parser (std/selfparse.z via selfhost/ast.z)
    // behind a byte-for-byte parity guard (RFC-0089 M2).
    if (std.mem.eql(u8, cmd, "ast")) {
        return runAst(alloc, rest, stdout, stderr);
    }

    // `z lex [--tokens] [--lexer=zig|self] <file...>` — token statistics (`toks=`) or the full
    // token stream. `--lexer=zig` (default) is the reference lexer in compiler/src/lexer.zig;
    // `--lexer=self` runs the Z-written lexer (std/selflex.z via selfhost/lex.z), which must
    // produce byte-identical output (tests/selfhost/run.sh).
    if (std.mem.eql(u8, cmd, "lex")) {
        return runLex(alloc, rest, stdout, stderr);
    }

    if (std.mem.eql(u8, cmd, "lsp")) {
        return lsp_cli.main(alloc, rest) catch |e| {
            try stderr.print("z lsp: {s}\n", .{@errorName(e)});
            return 1;
        };
    }

    if (std.mem.eql(u8, cmd, "ui")) {
        if (rest.len < 2) {
            try stderr.writeAll("z ui: usage: z ui <dump|emit-z> <file.zui> [-o OUT]\n");
            return 2;
        }
        var ui_out: ?[]const u8 = null;
        var ui_i: usize = 2;
        while (ui_i < rest.len) : (ui_i += 1) {
            const a = rest[ui_i];
            if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) {
                ui_i += 1;
                if (ui_i >= rest.len) {
                    try stderr.writeAll("z ui: -o requires a path\n");
                    return 2;
                }
                ui_out = rest[ui_i];
            } else {
                try stderr.print("z ui: unknown option '{s}'\n", .{a});
                return 2;
            }
        }
        return cmdUi(alloc, rest[0], rest[1], ui_out, stdout, stderr);
    }

    try stderr.print("z: unknown command '{s}' (try `z help`)\n", .{cmd});
    return 2;
}

// ---------------------------------------------------------------------------
// `z lex` / `z ast` — argument parsing + the Z-written lexer (RFC-0089 M1)
// ---------------------------------------------------------------------------

const lex_usage =
    "  usage: z lex [--tokens] [--lexer=zig|self] <file...>\n" ++
    "    (--lexer=zig = reference lexer, default; --lexer=self = std/selflex.z)\n";

const ast_usage =
    "  usage: z ast [--stmts] [--parser=zig|self] <file...>\n" ++
    "    (--parser=zig = reference parser, default; --parser=self = std/selfparse.z, which\n" ++
    "     refuses to print any dump it cannot verify byte-for-byte against `z ast`)\n";

fn isOption(a: []const u8) bool {
    return a.len > 1 and a[0] == '-';
}

/// `z lex [--tokens] [--lexer=zig|self] <file...>`.
fn runLex(alloc: std.mem.Allocator, rest: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    var tokens = false;
    var use_self = false;
    var files = std.ArrayList([]const u8).init(alloc);
    defer files.deinit();
    var end_of_opts = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--tokens")) {
            tokens = true;
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "--lexer=")) {
            const v = a["--lexer=".len..];
            if (std.mem.eql(u8, v, "zig")) {
                use_self = false;
            } else if (std.mem.eql(u8, v, "self")) {
                use_self = true;
            } else {
                try stderr.print("z lex: invalid --lexer value '{s}' (expected zig|self)\n", .{v});
                try stderr.writeAll(lex_usage);
                return 2;
            }
        } else if (!end_of_opts and isOption(a)) {
            try stderr.print("z lex: unknown option '{s}'\n", .{a});
            try stderr.writeAll(lex_usage);
            return 2;
        } else {
            try files.append(a);
        }
    }
    if (files.items.len == 0) {
        try stderr.writeAll("z lex: no input files\n");
        try stderr.writeAll(lex_usage);
        return 2;
    }
    if (use_self) return lexWithSelfLexer(alloc, tokens, files.items, stderr);
    return lexWithReference(alloc, tokens, files.items, stdout);
}

/// The reference (Zig) lexer path — byte-for-byte the pre-M1 behaviour of `z lex`.
fn lexWithReference(
    alloc: std.mem.Allocator,
    tokens: bool,
    files: []const []const u8,
    stdout: anytype,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    for (files) |path| {
        const src = std.fs.cwd().readFileAlloc(arena_state.allocator(), path, 64 * 1024 * 1024) catch {
            if (tokens) {
                try stdout.print("{s} read_failed\n", .{path});
            } else {
                try stdout.print("{s} toks=0 errors=1\n", .{path});
            }
            continue;
        };
        var bag = diag.DiagBag.init(arena_state.allocator());
        const toks = lexer.tokenize(arena_state.allocator(), src, &bag) catch {
            if (tokens) {
                try stdout.print("{s} lex_failed\n", .{path});
            } else {
                try stdout.print("{s} toks=0 errors={d}\n", .{ path, bag.error_count });
            }
            continue;
        };
        if (tokens) {
            // `<path> tokens=<n> errors=<n>` then `<tag> <line> <col> <offset> <len>` per token.
            try stdout.print("{s} tokens={d} errors={d}\n", .{ path, toks.len - 1, bag.error_count });
            for (toks) |t| {
                if (t.tag == .eof) continue;
                try stdout.print("{s} {d} {d} {d} {d}\n", .{ @tagName(t.tag), t.line, t.col, t.offset, t.text.len });
            }
        } else {
            var n: usize = 0;
            for (toks) |t| {
                switch (t.tag) {
                    .newline, .line_comment, .doc_comment, .block_comment, .eof => {},
                    else => n += 1,
                }
            }
            try stdout.print("{s} toks={d} errors={d}\n", .{ path, n, bag.error_count });
        }
    }
    return 0;
}

/// `z lex --lexer=self`: locate the Z-written lexer CLI and run it with the same arguments.
///
/// Mechanism (chosen over linking in-process, see docs/report): the Z lexer is a **separate
/// executable**, exactly like the Z backend of `z build --cc=self` (`$Z_SELF_BACKEND` →
/// `<z exe dir>/zself` → `zig-out/bin/zself`) and the Z diagnostic scanner (`$Z_SELF_DIAG`).
/// Linking it in-process is not honest: `.z` sources are compiled by `z` itself (C99 → zig cc),
/// so there is no object file the Zig CLI could import; `@cImport`-ing a freshly generated C
/// lexer inside the CLI would mean generating + compiling C during a lex run.
///
/// Lookup order: `$Z_SELF_LEXER` → `<z executable dir>/zlex` → `zig-out/bin/zlex`.
/// Build it once with: `z build selfhost/lex.z -o zig-out/bin/zlex`.
///
/// stdout/stderr are inherited, so the child's bytes reach the caller unmodified (no re-encoding,
/// no buffering differences) — only then is "byte-identical to the Zig lexer" a meaningful gate.
fn lexWithSelfLexer(
    alloc: std.mem.Allocator,
    tokens: bool,
    files: []const []const u8,
    stderr: anytype,
) !u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var zlex_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cli: []const u8 = "zig-out/bin/zlex";
    if (std.posix.getenv("Z_SELF_LEXER")) |envp| {
        if (envp.len > 0) cli = envp;
    } else if (std.fs.selfExeDirPath(&dir_buf)) |dir| {
        cli = std.fmt.bufPrint(&zlex_buf, "{s}/zlex", .{dir}) catch "zig-out/bin/zlex";
    } else |_| {}
    std.fs.cwd().access(cli, .{}) catch {
        try stderr.print(
            "z lex --lexer=self: the Z-written lexer is not available at '{s}'.\n" ++
                "  build it once with: z build selfhost/lex.z -o zig-out/bin/zlex\n" ++
                "  (or set Z_SELF_LEXER to an existing zlex binary)\n",
            .{cli},
        );
        return 2;
    };
    var argv = std.ArrayList([]const u8).init(alloc);
    defer argv.deinit();
    try argv.append(cli);
    if (tokens) try argv.append("--tokens");
    for (files) |f| try argv.append(f);
    var child = std.process.Child.init(argv.items, alloc);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    const term = child.spawnAndWait() catch |e| {
        try stderr.print("z lex --lexer=self: could not run '{s}': {s}\n", .{ cli, @errorName(e) });
        return 2;
    };
    return switch (term) {
        .Exited => |c| @intCast(c),
        else => 1,
    };
}

/// `z ast [--stmts] [--parser=zig|self] <file...>` — top-level declaration dump (stage B2) or
/// statement/expression dump (stage B3) from the reference parser, or from the Z-written parser
/// (`--parser=self`, behind a parity guard). Unknown options are an error (RFC-0089 §4).
fn runAst(alloc: std.mem.Allocator, rest: []const []const u8, stdout: anytype, stderr: anytype) !u8 {
    var stmts = false;
    var use_self = false;
    var files = std.ArrayList([]const u8).init(alloc);
    defer files.deinit();
    var end_of_opts = false;
    for (rest) |a| {
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--stmts")) {
            stmts = true;
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "--parser=")) {
            const v = a["--parser=".len..];
            if (std.mem.eql(u8, v, "zig")) {
                use_self = false;
            } else if (std.mem.eql(u8, v, "self")) {
                use_self = true;
            } else {
                try stderr.print("z ast: invalid --parser value '{s}' (expected zig|self)\n", .{v});
                try stderr.writeAll(ast_usage);
                return 2;
            }
        } else if (!end_of_opts and isOption(a)) {
            try stderr.print("z ast: unknown option '{s}'\n", .{a});
            try stderr.writeAll(ast_usage);
            return 2;
        } else {
            try files.append(a);
        }
    }
    if (files.items.len == 0) {
        try stderr.writeAll("z ast: no input files\n");
        try stderr.writeAll(ast_usage);
        return 2;
    }
    if (use_self) return astWithSelfParser(alloc, stmts, files.items, stdout, stderr);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    for (files.items) |path| {
        try stdout.writeAll(try referenceDump(arena_state.allocator(), path, stmts));
    }
    return 0;
}

/// The reference (Zig) parser's dump for one file: **exactly** the bytes `z ast <file>` prints.
///
/// Both the plain path and the `--parser=self` parity guard go through this one function, so the
/// oracle used by the guard can never drift from the oracle a user sees (RFC-0089 M2).
fn referenceDump(alloc: std.mem.Allocator, path: []const u8, stmts: bool) ![]const u8 {
    var buf = std.ArrayList(u8).init(alloc);
    const w = buf.writer();
    const src = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024 * 1024) catch {
        try w.print("{s} read_failed\n", .{path});
        return buf.toOwnedSlice();
    };
    var bag = diag.DiagBag.init(alloc);
    var file = parser.parseFile(alloc, src, &bag) catch {
        if (stmts) {
            try w.print("{s} parse_failed\n", .{path});
        } else {
            try w.print("{s} parse_failed errors={d}\n", .{ path, bag.error_count });
        }
        return buf.toOwnedSlice();
    };
    if (stmts) {
        try dumpBodies(alloc, w, path, &file);
    } else {
        try dumpAstFile(alloc, w, path, &file);
    }
    return buf.toOwnedSlice();
}

const SelfParserRun = struct {
    dump: []const u8,
    err: []const u8,
};

/// `z ast --parser=self`: run the **Z-written** parser (`std/selfparse.z` via `selfhost/ast.z`) and
/// print its dump only after it has been verified byte-for-byte against the reference parser.
///
/// Mechanism (identical to `z lex --lexer=self`, see `lexWithSelfLexer`): the Z parser is a
/// **separate executable**, located `$Z_SELF_PARSER` → `<z executable dir>/zast` → `zig-out/bin/zast`,
/// built once with `z build selfhost/ast.z -o zig-out/bin/zast`. There is **no silent fallback**: a
/// missing binary is a hard error (rc=2) with the bootstrap hint.
///
/// Honesty property (RFC-0089 M2, the crucial design decision): the Z parser still prints a dump
/// rather than building a real AST table, and it is **not** at parity everywhere — 5 corpus files
/// diverge from `z ast` because of a reference-implementation quirk (`as`/`catch` precedence across
/// a line break inside a call's parenthesised argument list), and whole classes of larger inputs
/// differ for other reasons. A user must never receive a plausible-but-different AST, so this runs
/// both parsers, compares all dumps first, and prints **nothing** unless every file matched. A
/// divergence is a loud failure (rc=1) naming the file and the first differing dump line.
fn astWithSelfParser(
    alloc: std.mem.Allocator,
    stmts: bool,
    files: []const []const u8,
    stdout: anytype,
    stderr: anytype,
) !u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var zast_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cli: []const u8 = "zig-out/bin/zast";
    if (std.posix.getenv("Z_SELF_PARSER")) |envp| {
        if (envp.len > 0) cli = envp;
    } else if (std.fs.selfExeDirPath(&dir_buf)) |dir| {
        cli = std.fmt.bufPrint(&zast_buf, "{s}/zast", .{dir}) catch "zig-out/bin/zast";
    } else |_| {}
    std.fs.cwd().access(cli, .{}) catch {
        try stderr.print(
            "z ast --parser=self: the Z-written parser is not available at '{s}'.\n" ++
                "  build it once with: z build selfhost/ast.z -o zig-out/bin/zast\n" ++
                "  (or set Z_SELF_PARSER to an existing zast binary)\n",
            .{cli},
        );
        return 2;
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Phase 1 — verify every input before printing anything (no partial, unverified dumps).
    var runs = std.ArrayList(SelfParserRun).init(arena);
    for (files) |path| {
        const reference = try referenceDump(arena, path, stmts);
        var argv = std.ArrayList([]const u8).init(arena);
        try argv.append(cli);
        if (stmts) try argv.append("--stmts");
        try argv.append(path);
        const res = std.process.Child.run(.{
            .allocator = arena,
            .argv = argv.items,
            .max_output_bytes = 64 * 1024 * 1024,
        }) catch |e| {
            try stderr.print("z ast --parser=self: could not run '{s}': {s}\n", .{ cli, @errorName(e) });
            return 2;
        };
        const rc: i32 = switch (res.term) {
            .Exited => |c| c,
            else => -1,
        };
        if (rc != 0) {
            try stderr.print(
                "z ast --parser=self: the Z-written parser failed on '{s}' (exit {d})\n",
                .{ path, rc },
            );
            if (res.stderr.len > 0) try stderr.writeAll(res.stderr);
            return 2;
        }
        if (!std.mem.eql(u8, reference, res.stdout)) {
            try reportAstDivergence(stderr, path, cli, stmts, reference, res.stdout);
            return 1;
        }
        try runs.append(.{ .dump = res.stdout, .err = res.stderr });
    }

    // Phase 2 — every dump matched the reference byte-for-byte: emit them in input order.
    for (runs.items) |r| {
        try stdout.writeAll(r.dump);
        if (r.err.len > 0) try stderr.writeAll(r.err);
    }
    return 0;
}

/// Loud refusal for `z ast --parser=self`: the Z parser's dump differs from the reference's, so no
/// dump is printed at all (a wrong-but-plausible AST is worse than an error).
fn reportAstDivergence(
    stderr: anytype,
    path: []const u8,
    cli: []const u8,
    stmts: bool,
    reference: []const u8,
    got: []const u8,
) !void {
    var ref_lines = std.mem.splitScalar(u8, reference, '\n');
    var got_lines = std.mem.splitScalar(u8, got, '\n');
    var n: usize = 1;
    var ref_first: []const u8 = "";
    var got_first: []const u8 = "";
    var where: usize = 0;
    while (true) : (n += 1) {
        const r = ref_lines.next();
        const g = got_lines.next();
        if (r == null and g == null) break;
        if (r == null or g == null or !std.mem.eql(u8, r.?, g.?)) {
            where = n;
            ref_first = r orelse "<end of dump>";
            got_first = g orelse "<end of dump>";
            break;
        }
    }
    try stderr.print(
        "z ast --parser=self: REFUSING to print an AST dump that differs from `z ast`.\n" ++
            "  file: {s}{s}\n" ++
            "  Z-written parser: {s}{s}\n" ++
            "  reference parser: z ast{s}\n" ++
            "  first difference at dump line {d}:\n" ++
            "    reference: {s}\n" ++
            "    self     : {s}\n" ++
            "  The Z parser (std/selfparse.z) is a dump-only side-by-side prototype until the RFC-0089\n" ++
            "  M2 AST-table work lands, and it is NOT at parity on every input. The 5 known-divergence\n" ++
            "  corpus files (`as`/`catch` precedence across a line break inside a call's argument list)\n" ++
            "  are tracked as KNOWN_DIFF in tests/selfhost/run.sh; other inputs may differ too.\n" ++
            "  Use plain `z ast` (the reference parser) for this file. `--parser=self` never prints a\n" ++
            "  dump it could not verify against the reference.\n",
        .{
            path,
            if (stmts) " (--stmts)" else "",
            cli,
            if (stmts) " --stmts" else "",
            if (stmts) " --stmts" else "",
            where,
            clipDumpLine(ref_first),
            clipDumpLine(got_first),
        },
    );
}

/// Dump lines can be thousands of bytes long; keep the refusal message readable.
fn clipDumpLine(s: []const u8) []const u8 {
    return if (s.len > 160) s[0..160] else s;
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
    return execBinaryEnv(alloc, bin, args, null, stdout, stderr);
}

fn execBinaryEnv(
    alloc: std.mem.Allocator,
    bin: []const u8,
    args: []const []const u8,
    env_opt: ?*std.process.EnvMap,
    stdout: anytype,
    stderr: anytype,
) !u8 {
    if (env_opt != null) {
        // §19: coverage runs need Z_COVERAGE_FILE propagated to the test binary.
        var argv = std.ArrayList([]const u8).init(alloc);
        try argv.append(bin);
        for (args) |a| try argv.append(a);
        var child = std.process.Child.init(argv.items, alloc);
        child.env_map = env_opt;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        try child.spawn();
        const out = try child.stdout.?.readToEndAlloc(alloc, 64 * 1024 * 1024);
        const err = try child.stderr.?.readToEndAlloc(alloc, 64 * 1024 * 1024);
        const term = try child.wait();
        try stdout.writeAll(out);
        try stderr.writeAll(err);
        return switch (term) {
            .Exited => |c| @intCast(c),
            else => 1,
        };
    }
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
/// §16.3.2: best-effort source commit for `z version` (reads `.git/HEAD`).
fn readGitCommit(alloc: std.mem.Allocator) ![]const u8 {
    const candidates = [_][]const u8{ ".git/HEAD", "../.git/HEAD", "../../.git/HEAD" };
    for (candidates) |rel| {
        const text = std.fs.cwd().readFileAlloc(alloc, rel, 4096) catch continue;
        if (text.len == 0) continue;
        if (std.mem.startsWith(u8, text, "ref: ")) {
            var ref = std.mem.trim(u8, text[5..], " \r\n\t");
            if (std.mem.indexOf(u8, ref, "refs/")) |i| ref = ref[i..];
            const dir = std.fs.path.dirname(rel) orelse ".";
            const ref_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, ref });
            const sha = std.fs.cwd().readFileAlloc(alloc, ref_path, 128) catch continue;
            const trimmed = std.mem.trim(u8, sha, " \r\n\t");
            if (trimmed.len >= 7) return trimmed[0..@min(trimmed.len, 40)];
            continue;
        }
        const trimmed = std.mem.trim(u8, text, " \r\n\t");
        if (trimmed.len >= 7) return trimmed[0..@min(trimmed.len, 40)];
    }
    return error.NotFound;
}

/// §7.4.2: known target triples for the platform-check matrix (`z check --target`).
const known_targets = [_][]const u8{ "x86_64-linux-musl", "x86_64-linux-gnu", "aarch64-linux-musl", "x86_64-windows-gnu" };

fn isKnownTarget(t: []const u8) bool {
    for (known_targets) |k| {
        if (std.mem.eql(u8, k, t)) return true;
    }
    return false;
}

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
    coverage: bool = false,
    parallel: bool = false,
    jobs: u32 = 0,
    fail_fast: bool = false,
    extra_targets: []const []const u8 = &.{},
};

const ParallelResult = struct {
    file: []const u8,
    out: []const u8,
    err: []const u8,
    rc: u8,
    build_failed: bool,
};

fn sanitizeBuildDir(alloc: std.mem.Allocator, file: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(alloc);
    try out.appendSlice("build/test/");
    for (file) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            try out.append(c);
        } else {
            try out.append('_');
        }
    }
    return out.toOwnedSlice();
}

fn cmdTestParallel(
    alloc: std.mem.Allocator,
    files: []const []const u8,
    opts: TestOpts,
    stdout: anytype,
    stderr: anytype,
) !u8 {
    _ = alloc;
    const pa = std.heap.page_allocator;
    const results = try pa.alloc(ParallelResult, files.len);
    var next = std.atomic.Value(usize).init(0);
    var stop = std.atomic.Value(bool).init(false);
    const jobs = @min(if (opts.jobs == 0) @as(u32, @intCast(std.Thread.getCpuCount() catch 4)) else opts.jobs, 8);
    const Worker = struct {
        fn run(
            idx: *std.atomic.Value(usize),
            stop_flag: *std.atomic.Value(bool),
            fs: []const []const u8,
            res: []ParallelResult,
            o: TestOpts,
        ) void {
            while (true) {
                if (stop_flag.load(.acquire)) return;
                const i = idx.fetchAdd(1, .monotonic);
                if (i >= fs.len) return;
                const f = fs[i];
                var bdir = sanitizeBuildDir(pa, f) catch {
                    res[i] = .{ .file = f, .out = "", .err = "out of memory\n", .rc = 2, .build_failed = true };
                    continue;
                };
                const bin = pipeline.build(pa, .{
                    .input = f,
                    .optimize = .Debug,
                    .test_mode = true,
                    .test_filter = o.filter,
                    .test_bench = o.bench,
                    .test_iters = o.iters,
                    .test_fuzz = o.fuzz,
                    .test_diff = o.diff,
                    .test_seed = o.seed,
                    .coverage = o.coverage,
                    .build_dir = bdir,
                }) catch |e| {
                    res[i] = .{
                        .file = f,
                        .out = "",
                        .err = std.fmt.allocPrint(pa, "z test: {s}: {s}\n", .{ f, @errorName(e) }) catch "z test: build error\n",
                        .rc = 1,
                        .build_failed = e == error.CompileFailed,
                    };
                    if (o.fail_fast) stop_flag.store(true, .release);
                    continue;
                };
                bdir = "";
                const child_res = std.process.Child.run(.{
                    .allocator = pa,
                    .argv = &.{bin},
                    .max_output_bytes = 64 * 1024 * 1024,
                }) catch {
                    res[i] = .{ .file = f, .out = "", .err = "z test: could not execute test binary\n", .rc = 1, .build_failed = false };
                    continue;
                };
                const rc: u8 = switch (child_res.term) {
                    .Exited => |c| @intCast(c),
                    else => 1,
                };
                res[i] = .{ .file = f, .out = child_res.stdout, .err = child_res.stderr, .rc = rc, .build_failed = false };
                if (rc != 0 and o.fail_fast) stop_flag.store(true, .release);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    var launched: usize = 0;
    const n_jobs: usize = @max(1, @min(@as(usize, jobs), files.len));
    while (launched < n_jobs) : (launched += 1) {
        threads[launched] = try std.Thread.spawn(.{}, Worker.run, .{ &next, &stop, files, results, opts });
    }
    for (threads[0..launched]) |t| t.join();
    var passed: usize = 0;
    var failed: usize = 0;
    for (results) |r| {
        try stdout.writeAll(r.out);
        try stderr.writeAll(r.err);
        if (r.rc == 0 and !r.build_failed) {
            passed += 1;
            if (!opts.bench) try stdout.print("ok   {s}\n", .{r.file});
        } else {
            failed += 1;
            try stdout.print("FAIL {s} (exit {d})\n", .{ r.file, r.rc });
        }
    }
    if (failed == 0) {
        try stdout.print("{s}: {d} passed\n", .{ if (opts.bench) "bench" else "test", passed });
        try stdout.print("parallel: jobs={d} files={d}\n", .{ n_jobs, files.len });
        return 0;
    }
    try stdout.print("{s}: {d} passed, {d} failed\n", .{ if (opts.bench) "bench" else "test", passed, failed });
    try stdout.print("parallel: jobs={d} files={d}\n", .{ n_jobs, files.len });
    return 1;
}

fn replIsDefinition(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const prefixes = [_][]const u8{
        "fn ",        "pub fn ",        "struct ",    "pub struct ", "enum ",
        "pub enum ",  "error ",         "const ",     "pub const ",  "import ",
        "interface ", "pub interface ", "impl ",      "pub impl ",   "trait ",
        "pub trait ", "class ",         "pub class ", "type ",       "pub type ",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, trimmed, p)) return true;
    }
    return false;
}

fn cmdRepl(alloc: std.mem.Allocator, stdout: anytype, stderr: anytype) !u8 {
    _ = alloc;
    const pa = std.heap.page_allocator;
    var defs = std.ArrayList(u8).init(pa);
    var stmts = std.ArrayList(u8).init(pa);
    defer defs.deinit();
    defer stmts.deinit();
    const stdin = std.io.getStdIn();
    var reader = stdin.reader();
    try stdout.writeAll("z repl (M3-26): definitions persist; statements accumulate and replay each evaluation.\n");
    try stdout.writeAll(":help for commands, :quit to exit.\n");
    while (true) {
        try stdout.writeAll("z> ");
        const maybe_line = try reader.readUntilDelimiterOrEofAlloc(pa, '\n', 1 << 20);
        const line_raw = maybe_line orelse break;
        const line = std.mem.trimRight(u8, line_raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, ":quit") or std.mem.eql(u8, trimmed, ":q")) break;
        if (std.mem.eql(u8, trimmed, ":help")) {
            try stdout.writeAll(":help  show this help\n:clear clear definitions/statements\n:show  print accumulated program\n:quit  exit\n");
            continue;
        }
        if (std.mem.eql(u8, trimmed, ":clear")) {
            defs.clearRetainingCapacity();
            stmts.clearRetainingCapacity();
            try stdout.writeAll("cleared\n");
            continue;
        }
        if (replIsDefinition(line)) {
            try defs.appendSlice(line);
            try defs.append('\n');
        } else {
            try stmts.appendSlice(line);
            try stmts.append('\n');
        }
        if (std.mem.eql(u8, trimmed, ":show")) {
            try stdout.writeAll("-- definitions --\n");
            try stdout.writeAll(defs.items);
            try stdout.writeAll("-- statements --\n");
            try stdout.writeAll(stmts.items);
            continue;
        }
        // Definitions go before main; statements accumulate inside it.
        var full = std.ArrayList(u8).init(pa);
        defer full.deinit();
        try full.appendSlice("module main;\n\nimport std.io;\n");
        try full.appendSlice(defs.items);
        try full.appendSlice("\nfn main() -> i32 {\n");
        try full.appendSlice(stmts.items);
        try full.appendSlice("\nreturn 0;\n}\n");
        const path = "/tmp/z_repl_session.z";
        std.fs.cwd().writeFile(.{ .sub_path = path, .data = full.items }) catch |e| {
            try stderr.print("z repl: cannot write session: {s}\n", .{@errorName(e)});
            continue;
        };
        _ = pipeline.build(pa, .{ .input = path, .output = "/tmp/z_repl_session", .optimize = .Debug }) catch |e| {
            if (e != error.CompileFailed) try stderr.print("z repl: {s}\n", .{@errorName(e)});
            continue;
        };
        const rc = execBinary(pa, "/tmp/z_repl_session", &.{}, stdout, stderr) catch |e| {
            try stderr.print("z repl: run failed: {s}\n", .{@errorName(e)});
            continue;
        };
        if (rc != 0) try stderr.print("z repl: program exited {d}\n", .{rc});
    }
    return 0;
}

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
    for (opts.extra_targets) |extra| {
        try files.append(extra);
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

    if (opts.parallel and files.items.len > 1) {
        return cmdTestParallel(alloc, files.items, opts, stdout, stderr);
    }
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
            .coverage = opts.coverage,
        }) catch |e| {
            if (e != error.CompileFailed) {
                try stderr.print("z test: {s}: {s}\n", .{ f, @errorName(e) });
            }
            failed += 1;
            continue;
        };
        var env_map: ?std.process.EnvMap = null;
        defer if (env_map) |*m| m.deinit();
        if (opts.coverage) {
            env_map = try std.process.getEnvMap(alloc);
            try env_map.?.put("Z_COVERAGE_FILE", "z-cov.txt");
        }
        const rc = try execBinaryEnv(alloc, bin, &.{}, if (env_map) |*m| m else null, stdout, stderr);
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

fn cmdUi(alloc: std.mem.Allocator, what: []const u8, path: []const u8, out_path: ?[]const u8, stdout: anytype, stderr: anytype) !u8 {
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
        if (out_path) |op| {
            std.fs.cwd().writeFile(.{ .sub_path = op, .data = z }) catch |e| {
                try stderr.print("z ui: cannot write {s}: {s}\n", .{ op, @errorName(e) });
                return 2;
            };
        } else {
            try stdout.writeAll(z);
        }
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

test "z check --json emits parseable diagnostics" {
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    const clean = try pipeline.checkJson(std.testing.allocator, "tests/negative/E0301_assign_to_let.z", &buf);
    try std.testing.expect(!clean);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items, .{});
    defer parsed.deinit();
    const diags = parsed.value.object.get("diagnostics").?.array;
    try std.testing.expect(diags.items.len >= 1);
    try std.testing.expectEqualStrings("E0301", diags.items[0].object.get("code").?.string);
}

test "version constants" {
    try std.testing.expect(version.len > 0);
    try std.testing.expectEqualStrings("z2026", edition);
}
