const std = @import("std");

/// Z toolchain build script.
///
/// - `zig build`          -> builds the `z` CLI (zig-out/bin/z)
/// - `zig build test`     -> runs all compiler unit tests
/// - `zig build run -- …` -> runs the `z` CLI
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
}
