const std = @import("std");

/// Z toolchain + IDE build script.
///
/// - `zig build`            -> builds the `z` CLI **and** the standalone `zide` IDE
///                             (zig-out/bin/z, zig-out/bin/zide[.exe])
/// - `zig build test`       -> compiler unit tests + the IDE's own test suite
/// - `zig build run -- …`   -> runs the `z` CLI
/// - `zig build run-ide -- …` -> runs `zide`
///
/// `zide` is its own program, not a `z` subcommand: it only borrows the compiler
/// frontend through the `langsrv` module below.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "z",
        .root_source_file = b.path("compiler/src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(exe);

    // ------------------------------------------------------------------
    // Official IDE — a standalone program (`zide` / `zide.exe`).
    //
    // It lives in ide/src/ and shares the compiler frontend with the CLI via
    // the `langsrv` module, so lexer/parser/checker/fmt exist exactly once.
    // ------------------------------------------------------------------
    const langsrv = b.createModule(.{
        .root_source_file = b.path("compiler/src/langsrv.zig"),
        .target = target,
        .optimize = optimize,
    });

    const zide = b.addExecutable(.{
        .name = "zide",
        .root_source_file = b.path("ide/src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    zide.root_module.addImport("langsrv", langsrv);
    b.installArtifact(zide);

    const run_ide = b.addRunArtifact(zide);
    run_ide.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_ide.addArgs(args);
    const run_ide_step = b.step("run-ide", "Run the standalone zide IDE");
    run_ide_step.dependOn(&run_ide.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the z CLI");
    run_step.dependOn(&run_cmd.step);

    // ------------------------------------------------------------------
    // Unit tests: one test binary per compiler module.
    // ------------------------------------------------------------------
    const test_step = b.step("test", "Run compiler unit tests");
    const test_modules = [_][]const u8{
        "token",
        "diag",
        "ast",
        "lexer",
        "parser",
        "instantiate",
        "types",
        "checker",
        "codegen_c",
        "pipeline",
        "fmt",
        "zui",
        "pkg",
        "doc",
        "fix",
        "lint_rules",
        "edition",
        "self",
    };
    // NOTE: run each module through `zig test` as a *system command* instead of
    // `addTest` + `addRunArtifact`. The latter runs the test binary with the
    // `--listen=-` build-protocol on stdout/stdin; compiler tests that spawn
    // children or print to stdout (e.g. `z build --stats` paths) corrupt that
    // protocol and deadlock `zig build test`. A plain `zig test` invocation is
    // robust for both CI and local gates.
    for (test_modules) |name| {
        const path = b.fmt("compiler/src/{s}.zig", .{name});
        const t = b.addSystemCommand(&.{ b.graph.zig_exe, "test", path });
        t.setCwd(b.path("."));
        test_step.dependOn(&t.step);
    }

    // The IDE is a separate program with its own test root. It needs the
    // `zfront` module, hence the explicit `--dep/-M` wiring (same reason as
    // above: a plain `zig test` keeps the stdout protocol clean).
    {
        const t = b.addSystemCommand(&.{
            b.graph.zig_exe,                "test",
            "--dep",                        "langsrv",
            "-Mroot=ide/src/test_root.zig", "-Mlangsrv=compiler/src/langsrv.zig",
        });
        t.setCwd(b.path("."));
        test_step.dependOn(&t.step);
    }
}
