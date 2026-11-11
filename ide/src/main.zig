//! `zide` — entry point of the **standalone** Z IDE program.
//!
//! `zide` is its own executable (install artifact of `zig build`), it is *not* a
//! subcommand of `z`. It only shares the compiler frontend with the toolchain,
//! through the `zfront` module, so the IDE and `z check` always agree.
//!
//! On Windows it opens a real Win32 window; everywhere else the same application
//! core runs headless so CI (and developers on Linux) can render deterministic
//! screenshots and run scripted UI smoke tests.
//!
//! OWNER: Lead.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const app_mod = @import("app.zig");
const win32 = @import("win32.zig");
const offscreen = @import("offscreen.zig");

pub const help_text =
    \\zide — the official Z language IDE (standalone program)
    \\
    \\USAGE:
    \\    zide [path...] [options]
    \\
    \\ARGS:
    \\    path...                a folder to open as a project and/or files to open
    \\
    \\OPTIONS:
    \\    --theme <dark|light>   color theme (default: from settings.json, else dark)
    \\    --size <WxH>           initial window size (default 1280x800)
    \\    --screenshot <out.png> render one frame offscreen and write a PNG, then exit
    \\    --selftest             run the scripted UI smoke test and exit
    \\    --out-dir <dir>        where --selftest writes its PNGs (default /tmp/ide-selftest)
    \\    --no-persist           do not read/write settings.json or the session file
    \\    -h, --help             show this help
    \\
    \\EXAMPLES:
    \\    zide                        open the current folder
    \\    zide examples               open the examples/ folder
    \\    zide examples/hello.z       open a single file
    \\    zide --screenshot /tmp/ide.png
    \\
    \\`zide` is a self-contained program (Win32 + GDI on Windows, headless
    \\elsewhere). Build it with `zig build`; on a Windows host the artifact is
    \\`zig-out/bin/zide.exe`.
    \\
;

pub const Args = struct {
    root: []const u8 = "",
    files: std.ArrayList([]const u8),
    theme: []const u8 = "",
    size: platform.Size = .{ .w = 1280, .h = 800 },
    screenshot: ?[]const u8 = null,
    selftest: bool = false,
    out_dir: []const u8 = "/tmp/ide-selftest",
    persist: bool = true,
    help: bool = false,

    pub fn init(alloc: std.mem.Allocator) Args {
        return .{ .files = std.ArrayList([]const u8).init(alloc) };
    }

    pub fn deinit(self: *Args) void {
        self.files.deinit();
    }
};

fn parseSize(s: []const u8) ?platform.Size {
    const x = std.mem.indexOfScalar(u8, s, 'x') orelse std.mem.indexOfScalar(u8, s, 'X') orelse return null;
    const w = std.fmt.parseInt(i32, s[0..x], 10) catch return null;
    const h = std.fmt.parseInt(i32, s[x + 1 ..], 10) catch return null;
    if (w < 200 or h < 150 or w > 8000 or h > 8000) return null;
    return .{ .w = w, .h = h };
}

/// Parse `z ide` arguments (already stripped of the leading `ide`).
pub fn parse(alloc: std.mem.Allocator, args: []const []const u8) !Args {
    var out = Args.init(alloc);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            out.help = true;
        } else if (std.mem.eql(u8, a, "--theme")) {
            i += 1;
            if (i < args.len) out.theme = args[i];
        } else if (std.mem.eql(u8, a, "--size")) {
            i += 1;
            if (i < args.len) out.size = parseSize(args[i]) orelse out.size;
        } else if (std.mem.eql(u8, a, "--screenshot")) {
            i += 1;
            if (i < args.len) out.screenshot = args[i];
        } else if (std.mem.eql(u8, a, "--selftest")) {
            out.selftest = true;
        } else if (std.mem.eql(u8, a, "--out-dir")) {
            i += 1;
            if (i < args.len) out.out_dir = args[i];
        } else if (std.mem.eql(u8, a, "--no-persist")) {
            out.persist = false;
        } else if (std.mem.startsWith(u8, a, "--")) {
            // Unknown flag: report through `help` so the caller prints usage.
            return error.UnknownFlag;
        } else {
            try out.files.append(a);
        }
    }
    return out;
}

/// Split positional paths into a project root (the first directory) and files.
/// The returned file list is allocated with `alloc` and owned by the caller.
fn resolvePaths(alloc: std.mem.Allocator, args: *const Args) !struct { root: []const u8, files: []const []const u8 } {
    var root: []const u8 = "";
    var files = std.ArrayList([]const u8).init(alloc);
    errdefer files.deinit();
    for (args.files.items) |p| {
        const st = std.fs.cwd().statFile(p) catch {
            try files.append(p);
            continue;
        };
        if (st.kind == .directory) {
            if (root.len == 0) root = p;
        } else {
            try files.append(p);
        }
    }
    return .{ .root = root, .files = try files.toOwnedSlice() };
}

pub fn runWithArgs(alloc: std.mem.Allocator, args: []const []const u8) !u8 {
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();

    var parsed = parse(alloc, args) catch |e| {
        try stderr.print("zide: {s}\n\n", .{@errorName(e)});
        try stderr.writeAll(help_text);
        return 2;
    };
    defer parsed.deinit();

    if (parsed.help) {
        try stdout.writeAll(help_text);
        return 0;
    }

    const paths = try resolvePaths(alloc, &parsed);
    defer alloc.free(paths.files);
    const headless = parsed.screenshot != null or parsed.selftest;

    const app = app_mod.App.create(alloc, .{
        .root = paths.root,
        .files = paths.files,
        .theme = parsed.theme,
        .size = parsed.size,
        .services = if (win32.supported) win32.services() else platform.Services{},
        .headless = headless,
        .persist = parsed.persist and !headless,
    }) catch |e| {
        try stderr.print("zide: cannot start: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer app.destroy();

    // ---- headless paths (work on every OS) -------------------------------
    if (parsed.screenshot) |out_path| {
        offscreen.screenshot(alloc, app, parsed.size.w, parsed.size.h, out_path) catch |e| {
            try stderr.print("zide: screenshot failed: {s}\n", .{@errorName(e)});
            return 1;
        };
        try stdout.print("wrote {s} ({d}x{d})\n", .{ out_path, parsed.size.w, parsed.size.h });
        return 0;
    }
    if (parsed.selftest) {
        offscreen.selfTest(alloc, app, parsed.size.w, parsed.size.h, parsed.out_dir) catch |e| {
            try stderr.print("zide: selftest FAILED: {s}\n", .{@errorName(e)});
            return 1;
        };
        try stdout.print("ide selftest: PASS (artifacts in {s})\n", .{parsed.out_dir});
        return 0;
    }

    // ---- interactive path ------------------------------------------------
    if (!win32.supported) {
        try stderr.print(
            \\zide: no windowing backend for this platform ({s}).
            \\
            \\`zide` runs natively on Windows (Win32 + GDI). On this host you can still
            \\exercise the full UI headlessly:
            \\
            \\    zide --screenshot /tmp/ide.png     # render one frame to PNG
            \\    zide --selftest                    # scripted UI smoke test
            \\
        , .{@tagName(builtin.os.tag)});
        return 3;
    }
    return win32.run(alloc, app, .{
        .title = app.title(),
        .width = parsed.size.w,
        .height = parsed.size.h,
    });
}

/// Process entry point of the `zide` executable (installed as `zide[.exe]`).
pub fn main() !u8 {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const argv = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, argv);
    // argv[0] is the program name; the IDE takes everything after it.
    const rest: []const []const u8 = if (argv.len > 1) argv[1..] else &.{};

    if (rest.len == 1 and (std.mem.eql(u8, rest[0], "--version") or std.mem.eql(u8, rest[0], "-V"))) {
        try std.io.getStdOut().writer().print("zide {s} (standalone IDE for the Z language)\n", .{app_mod.version});
        return 0;
    }
    return runWithArgs(alloc, rest);
}

test "parse defaults" {
    const alloc = std.testing.allocator;
    var a = try parse(alloc, &.{});
    defer a.deinit();
    try std.testing.expectEqual(@as(usize, 0), a.files.items.len);
    try std.testing.expect(!a.selftest);
    try std.testing.expect(a.screenshot == null);
    try std.testing.expect(a.persist);
}

test "parse flags" {
    const alloc = std.testing.allocator;
    var a = try parse(alloc, &.{ "examples", "examples/hello.z", "--theme", "light", "--size", "1024x768", "--screenshot", "/tmp/x.png", "--no-persist" });
    defer a.deinit();
    try std.testing.expectEqualStrings("light", a.theme);
    try std.testing.expectEqual(@as(i32, 1024), a.size.w);
    try std.testing.expectEqual(@as(i32, 768), a.size.h);
    try std.testing.expectEqualStrings("/tmp/x.png", a.screenshot.?);
    try std.testing.expect(!a.persist);
    try std.testing.expectEqual(@as(usize, 2), a.files.items.len);
}

test "parse rejects unknown flag" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.UnknownFlag, parse(alloc, &.{"--nope"}));
}

test "parse size" {
    try std.testing.expectEqual(@as(i32, 1280), parseSize("1280x800").?.w);
    try std.testing.expect(parseSize("1280") == null);
    try std.testing.expect(parseSize("axb") == null);
    try std.testing.expect(parseSize("10x10") == null);
}
