//! Task execution for the Z IDE — check / build / run / test / lint / fmt.
//!
//! OWNER: lang (ide-lang). Contract: `docs/ide-architecture.md` §6.
//!
//! Design:
//!  * One child process at a time (`std.process.Child`), stdout+stderr piped.
//!  * `start` is non-blocking: it echoes the command into the output buffer and
//!    spawns. `poll` is the only place that reads and reaps; the app calls it
//!    once per tick.
//!  * POSIX: the pipes are put in non-blocking mode and `poll` drains whatever
//!    is available (read-until-`WouldBlock`), so it never blocks the UI.
//!  * Windows: `std.posix.poll` cannot wait on pipes (it is `WSAPoll`, sockets
//!    only), so `poll` degrades to a **blocking** drain-to-EOF of both pipes
//!    followed by `wait()`. The UI thread therefore blocks for the duration of
//!    the task on Windows; this is the documented trade-off until a
//!    reader-thread-based implementation lands (the Windows build must simply
//!    compile and behave correctly, which it does).
//!  * Output is accumulated in `buf` with a 256 KB cap; when the cap is hit the
//!    **head** is dropped and a `…(truncated)…` marker is kept at the front
//!    (the tail — where the real error is — is preserved).
//!  * Diagnostics are parsed from the output as
//!    `path:line:col: error[E0301]: msg` (also `warning[L0003]` / `note[...]`)
//!    into clickable `Problem`s with 0-based line/col. Lines that start with
//!    `$ ` are the echoed command and are never parsed as problems.

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

/// Output cap (§6: 256 KB ring).
pub const max_output: usize = 256 * 1024;
/// Marker kept at the head of `output()` once truncation kicked in.
const trunc_marker = "\u{2026}(truncated)\u{2026}\n";
/// Read chunk size used by `poll`.
const read_chunk: usize = 16 * 1024;
/// Refuse to buffer a single line longer than this when parsing problems.
const max_line_bytes: usize = 64 * 1024;

/// `test` is a Zig keyword, so the contract's `TaskKind.test` is `.@"test"`.
pub const TaskKind = enum { check, build, run, @"test", lint, fmt, custom };

pub const TaskStatus = enum { idle, running, ok, failed, cancelled };

pub const Problem = struct {
    path: []const u8,
    /// 0-based line.
    line: u32,
    /// 0-based byte column.
    col: u32,
    /// 0 = error, 1 = warning, 2 = note (same ladder as `lang.Diag`).
    severity: u8,
    code: []const u8,
    message: []const u8,
};

pub const Runner = struct {
    alloc: std.mem.Allocator,
    /// Working directory of the child ("" = inherit).
    cwd: []const u8,
    /// The `z` executable; absolute path or a bare name resolved through PATH.
    z_exe: []const u8,
    /// Accumulated stdout+stderr (capped at `max_output`).
    buf: std.ArrayList(u8),
    truncated: bool = false,
    /// Partial line carried across chunks for problem parsing.
    line: std.ArrayList(u8),
    probs: std.ArrayList(Problem),
    /// Owned copies of `custom` task arguments (freed on reset/deinit).
    owned_args: std.ArrayList([]const u8),
    child: ?std.process.Child = null,
    state: TaskStatus = .idle,
    stdout_done: bool = false,
    stderr_done: bool = false,

    pub fn init(alloc: std.mem.Allocator, cwd: []const u8, z_exe: []const u8) Runner {
        return .{
            .alloc = alloc,
            .cwd = alloc.dupe(u8, cwd) catch "",
            .z_exe = alloc.dupe(u8, if (z_exe.len == 0) "z" else z_exe) catch "z",
            .buf = std.ArrayList(u8).init(alloc),
            .line = std.ArrayList(u8).init(alloc),
            .probs = std.ArrayList(Problem).init(alloc),
            .owned_args = std.ArrayList([]const u8).init(alloc),
        };
    }

    pub fn deinit(self: *Runner) void {
        self.killChild();
        self.freeProblems();
        self.freeArgs();
        self.probs.deinit();
        self.owned_args.deinit();
        self.line.deinit();
        self.buf.deinit();
        if (self.cwd.len != 0) self.alloc.free(self.cwd);
        if (self.z_exe.len != 0) self.alloc.free(self.z_exe);
    }

    // -- control -----------------------------------------------------------

    /// Spawn the task (non-blocking). The command line is echoed into the
    /// output buffer before spawning so the panel shows what is running.
    pub fn start(self: *Runner, kind: TaskKind, arg: ?[]const u8) !void {
        if (self.state == .running) return error.TaskAlreadyRunning;
        self.reset();

        var argv = std.ArrayList([]const u8).init(self.alloc);
        defer argv.deinit();
        try argv.append(self.z_exe);
        if (kind == .custom) {
            if (arg) |a| try self.splitArgs(&argv, a);
        } else {
            try argv.append(switch (kind) {
                .check => "check",
                .build => "build",
                .run => "run",
                .@"test" => "test",
                .lint => "lint",
                .fmt => "fmt",
                .custom => unreachable,
            });
            if (arg) |a| if (a.len != 0) try argv.append(a);
        }
        try self.echoCommand(argv.items);

        var child = std.process.Child.init(argv.items, self.alloc);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        child.cwd = if (self.cwd.len == 0) null else self.cwd;
        // Spawning can fail up front on some platforms (Windows: missing binary);
        // on POSIX the exec error only appears in `poll`/`wait`.
        child.spawn() catch |e| {
            self.state = .failed;
            self.appendRaw("\n") catch {};
            const msg = std.fmt.allocPrint(self.alloc, "cannot start '{s}': {s}\n", .{ self.z_exe, @errorName(e) }) catch "";
            defer if (msg.len != 0) self.alloc.free(msg);
            self.appendRaw(msg) catch {};
            return e;
        };
        self.child = child;
        self.state = .running;
        self.stdout_done = false;
        self.stderr_done = false;
        if (comptime !is_windows) {
            if (self.child) |*c| {
                if (c.stdout) |f| setNonBlocking(f) else self.stdout_done = true;
                if (c.stderr) |f| setNonBlocking(f) else self.stderr_done = true;
            }
        }
    }

    /// Read whatever output is available and update the status.
    /// Returns true on the poll in which the child finished.
    pub fn poll(self: *Runner) bool {
        if (self.state != .running) return false;
        const c = if (self.child) |*child| child else return false;

        if (comptime is_windows) {
            // Degraded (see the file comment): drain both pipes to EOF. These
            // reads block until the child exits or closes its streams.
            self.pumpBlocking(c);
            self.stdout_done = true;
            self.stderr_done = true;
        } else {
            self.pumpReady(c);
            if (!(self.stdout_done and self.stderr_done)) return false;
        }

        if (c.wait()) |term| {
            self.child = null;
            self.flushLine();
            self.state = switch (term) {
                .Exited => |code| if (code == 0) .ok else .failed,
                else => .failed,
            };
            return true;
        } else |e| {
            // POSIX reports `exec` failures (missing binary, EACCES) from `wait`,
            // not from `spawn`; keep the IDE alive and show it in the panel.
            self.child = null;
            self.flushLine();
            self.state = .failed;
            const msg = std.fmt.allocPrint(self.alloc, "cannot start '{s}': {s}\n", .{ self.z_exe, @errorName(e) }) catch "";
            defer if (msg.len != 0) self.alloc.free(msg);
            self.appendRaw(msg) catch {};
            return true;
        }
    }

    /// Kill the running child (real termination); the final status becomes
    /// `cancelled`.
    pub fn cancel(self: *Runner) void {
        self.killChild();
        if (self.state == .running) self.state = .cancelled;
        self.flushLine();
    }

    pub fn running(self: *const Runner) bool {
        return self.state == .running;
    }

    pub fn output(self: *const Runner) []const u8 {
        return self.buf.items;
    }

    /// Parsed, clickable diagnostics (0-based line/col).
    pub fn problems(self: *const Runner) []const Problem {
        return self.probs.items;
    }

    pub fn status(self: *const Runner) TaskStatus {
        return self.state;
    }

    // -- internals ---------------------------------------------------------

    fn killChild(self: *Runner) void {
        if (self.child) |*c| {
            _ = c.kill() catch {};
            self.child = null;
        }
    }

    fn reset(self: *Runner) void {
        self.killChild();
        self.buf.clearRetainingCapacity();
        self.truncated = false;
        self.line.clearRetainingCapacity();
        self.freeProblems();
        self.freeArgs();
        self.state = .idle;
        self.stdout_done = false;
        self.stderr_done = false;
    }

    fn freeProblems(self: *Runner) void {
        for (self.probs.items) |p| {
            self.alloc.free(p.path);
            self.alloc.free(@constCast(p.code));
            self.alloc.free(@constCast(p.message));
        }
        self.probs.clearRetainingCapacity();
    }

    fn freeArgs(self: *Runner) void {
        for (self.owned_args.items) |a| self.alloc.free(a);
        self.owned_args.clearRetainingCapacity();
    }

    /// Very small command-line splitter for `custom` tasks: whitespace
    /// separated, no quoting (documented limitation).
    fn splitArgs(self: *Runner, argv: *std.ArrayList([]const u8), line: []const u8) !void {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        while (it.next()) |part| {
            const owned = try self.alloc.dupe(u8, part);
            try self.owned_args.append(owned);
            try argv.append(owned);
        }
    }

    fn echoCommand(self: *Runner, argv: []const []const u8) !void {
        try self.buf.appendSlice("$ ");
        for (argv, 0..) |a, i| {
            if (i > 0) try self.buf.append(' ');
            try self.buf.appendSlice(a);
        }
        try self.buf.append('\n');
        self.trim();
    }

    fn appendRaw(self: *Runner, bytes: []const u8) !void {
        try self.buf.appendSlice(bytes);
        self.trim();
    }

    /// Append child output, feed the problem parser, keep the cap.
    fn appendOutput(self: *Runner, bytes: []const u8) !void {
        try self.buf.appendSlice(bytes);
        self.consumeLines(bytes);
        self.trim();
    }

    fn trim(self: *Runner) void {
        if (self.buf.items.len <= max_output) return;
        const keep = max_output - trunc_marker.len;
        const drop = self.buf.items.len - keep;
        std.mem.copyForwards(u8, self.buf.items[0..], self.buf.items[drop..]);
        self.buf.shrinkRetainingCapacity(keep);
        std.mem.copyForwards(u8, self.buf.items[0..trunc_marker.len], trunc_marker);
        self.truncated = true;
    }

    fn consumeLines(self: *Runner, bytes: []const u8) void {
        for (bytes) |c| {
            if (c == '\n') {
                self.parseLine();
                continue;
            }
            if (self.line.items.len >= max_line_bytes) {
                self.line.clearRetainingCapacity();
                continue;
            }
            self.line.append(c) catch return;
        }
    }

    fn flushLine(self: *Runner) void {
        if (self.line.items.len != 0) self.parseLine();
    }

    fn parseLine(self: *Runner) void {
        const raw = self.line.items;
        defer self.line.clearRetainingCapacity();
        if (raw.len == 0) return;
        const line = std.mem.trimRight(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "$ ")) return; // echoed command line
        const p = parseProblemLine(self.alloc, line) orelse return;
        if (self.probs.items.len >= 4096) {
            self.alloc.free(p.path);
            self.alloc.free(@constCast(p.code));
            self.alloc.free(@constCast(p.message));
            return;
        }
        self.probs.append(p) catch {
            self.alloc.free(p.path);
            self.alloc.free(@constCast(p.code));
            self.alloc.free(@constCast(p.message));
        };
    }

    // -- reading -----------------------------------------------------------

    fn pumpReady(self: *Runner, child: *std.process.Child) void {
        if (!self.stdout_done) if (child.stdout) |f| self.pumpOne(f, true);
        if (!self.stderr_done) if (child.stderr) |f| self.pumpOne(f, false);
    }

    /// POSIX non-blocking drain: read until `WouldBlock` (or EOF).
    fn pumpOne(self: *Runner, file: std.fs.File, is_stdout: bool) void {
        if (comptime is_windows) {
            self.pumpBlockingOne(file, is_stdout);
            return;
        }
        var buf: [read_chunk]u8 = undefined;
        while (true) {
            const n = std.posix.read(file.handle, &buf) catch |e| switch (e) {
                error.WouldBlock => return,
                else => {
                    self.markDone(is_stdout);
                    return;
                },
            };
            if (n == 0) {
                self.markDone(is_stdout);
                return;
            }
            self.appendOutput(buf[0..n]) catch {
                self.markDone(is_stdout);
                return;
            };
        }
    }

    fn pumpBlocking(self: *Runner, child: *std.process.Child) void {
        if (child.stdout) |f| self.pumpBlockingOne(f, true);
        if (child.stderr) |f| self.pumpBlockingOne(f, false);
    }

    /// Blocking drain used on Windows (and available for tests).
    fn pumpBlockingOne(self: *Runner, file: std.fs.File, is_stdout: bool) void {
        var buf: [read_chunk]u8 = undefined;
        while (true) {
            const n = file.read(&buf) catch {
                self.markDone(is_stdout);
                return;
            };
            if (n == 0) {
                self.markDone(is_stdout);
                return;
            }
            self.appendOutput(buf[0..n]) catch {
                self.markDone(is_stdout);
                return;
            };
        }
    }

    fn markDone(self: *Runner, is_stdout: bool) void {
        if (is_stdout) {
            self.stdout_done = true;
            self.flushLine();
        } else {
            self.stderr_done = true;
        }
    }
};

/// Put a pipe into non-blocking mode (POSIX only; no-op on Windows).
fn setNonBlocking(file: std.fs.File) void {
    if (comptime is_windows) return;
    const fd = file.handle;
    const raw = std.posix.fcntl(fd, std.posix.F.GETFL, 0) catch return;
    var flags: std.posix.O = @bitCast(@as(u32, @intCast(raw)));
    flags.NONBLOCK = true;
    _ = std.posix.fcntl(fd, std.posix.F.SETFL, @as(u32, @bitCast(flags))) catch return;
}

// ---------------------------------------------------------------------------
// Diagnostic line parsing
// ---------------------------------------------------------------------------

/// Parse `path:line:col: error[E0301]: message` (also `warning[L0003]`,
/// `note[...]`, and the code-less `error: message` form). Line/col are
/// converted to 0-based. Returns `null` for anything else.
pub fn parseProblemLine(alloc: std.mem.Allocator, line_in: []const u8) ?Problem {
    const line = std.mem.trim(u8, line_in, " \t\r");
    if (line.len == 0) return null;
    // Separator between `path:line:col` and the severity word. A Windows drive
    // letter ("C:\x") is not followed by a space, so the first `": "` is the
    // right one.
    const sep = std.mem.indexOf(u8, line, ": ") orelse return null;
    const prefix = line[0..sep];
    const c2 = std.mem.lastIndexOfScalar(u8, prefix, ':') orelse return null;
    const before = prefix[0..c2];
    const c1 = std.mem.lastIndexOfScalar(u8, before, ':') orelse return null;
    const path = before[0..c1];
    if (path.len == 0) return null;
    const line_txt = before[c1 + 1 ..];
    const col_txt = prefix[c2 + 1 ..];
    const ln = std.fmt.parseInt(u32, line_txt, 10) catch return null;
    const cl = std.fmt.parseInt(u32, col_txt, 10) catch return null;
    if (ln == 0) return null;

    var rest = line[sep + 2 ..];
    const severity: u8 = blk: {
        if (std.mem.startsWith(u8, rest, "error")) {
            rest = rest["error".len..];
            break :blk 0;
        }
        if (std.mem.startsWith(u8, rest, "warning")) {
            rest = rest["warning".len..];
            break :blk 1;
        }
        if (std.mem.startsWith(u8, rest, "note")) {
            rest = rest["note".len..];
            break :blk 2;
        }
        if (std.mem.startsWith(u8, rest, "hint")) {
            rest = rest["hint".len..];
            break :blk 2;
        }
        return null;
    };
    var code: []const u8 = "";
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
        code = rest[1..close];
        rest = rest[close + 1 ..];
    }
    if (rest.len > 0 and rest[0] == ':') rest = rest[1..];
    const message = std.mem.trimLeft(u8, rest, " ");

    const owned_path = alloc.dupe(u8, path) catch return null;
    const owned_code = alloc.dupe(u8, code) catch {
        alloc.free(owned_path);
        return null;
    };
    const owned_msg = alloc.dupe(u8, message) catch {
        alloc.free(owned_path);
        alloc.free(owned_code);
        return null;
    };
    return .{
        .path = owned_path,
        .line = ln - 1,
        .col = cl - 1,
        .severity = severity,
        .code = owned_code,
        .message = owned_msg,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn tmpRunner(cwd: []const u8, exe: []const u8) Runner {
    return Runner.init(testing.allocator, cwd, exe);
}

fn waitDone(r: *Runner) !void {
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        if (r.poll()) return;
        std.time.sleep(2 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

test "parseProblemLine: error/warning/note, windows paths, rejects noise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const e = parseProblemLine(a, "src/main.z:12:5: error[E0301]: cannot assign to immutable binding 'x'").?;
    try testing.expectEqualStrings("src/main.z", e.path);
    try testing.expectEqual(@as(u32, 11), e.line); // 0-based
    try testing.expectEqual(@as(u32, 4), e.col);
    try testing.expectEqual(@as(u8, 0), e.severity);
    try testing.expectEqualStrings("E0301", e.code);
    try testing.expect(std.mem.indexOf(u8, e.message, "immutable") != null);

    const w = parseProblemLine(a, "a.z:3:9: warning[L0003]: unused variable 'v'").?;
    try testing.expectEqual(@as(u8, 1), w.severity);
    try testing.expectEqualStrings("L0003", w.code);
    try testing.expectEqual(@as(u32, 2), w.line);

    const n = parseProblemLine(a, "a.z:1:1: note[E0105]: module not found").?;
    try testing.expectEqual(@as(u8, 2), n.severity);

    // no code
    const plain = parseProblemLine(a, "a.z:2:3: error: boom").?;
    try testing.expectEqualStrings("", plain.code);
    try testing.expectEqualStrings("boom", plain.message);

    // Windows path with a drive letter
    const win = parseProblemLine(a, "C:\\work\\a.z:7:2: error[E0201]: undefined symbol 'x'").?;
    try testing.expectEqualStrings("C:\\work\\a.z", win.path);
    try testing.expectEqual(@as(u32, 6), win.line);

    // noise is ignored
    try testing.expect(parseProblemLine(a, "$ z check a.z") == null);
    try testing.expect(parseProblemLine(a, "fn main() -> void {") == null);
    try testing.expect(parseProblemLine(a, "") == null);
    try testing.expect(parseProblemLine(a, "z: cannot read file") == null);
}

test "runner: echo task captures output and reports ok" {
    if (is_windows) return error.SkipZigTest;
    var r = tmpRunner(".", "/bin/echo");
    defer r.deinit();
    try r.start(.custom, "hello z ide");
    try testing.expect(r.running());
    try waitDone(&r);
    try testing.expectEqual(TaskStatus.ok, r.status());
    try testing.expect(!r.running());
    const out = r.output();
    try testing.expect(std.mem.indexOf(u8, out, "$ /bin/echo hello z ide") != null);
    try testing.expect(std.mem.indexOf(u8, out, "hello z ide") != null);
    try testing.expectEqual(@as(usize, 0), r.problems().len);
}

test "runner: diagnostics in the output become clickable Problems" {
    if (is_windows) return error.SkipZigTest;
    var r = tmpRunner(".", "/bin/echo");
    defer r.deinit();
    // A compiler-style diagnostic written to stdout.
    try r.start(.custom, "a.z:3:5: error[E0301]: bad");
    try waitDone(&r);
    try testing.expectEqual(TaskStatus.ok, r.status());
    const probs = r.problems();
    // the echoed `$ …` line must not be parsed as a problem
    try testing.expectEqual(@as(usize, 1), probs.len);
    if (probs.len == 1) {
        try testing.expectEqualStrings("a.z", probs[0].path);
        try testing.expectEqual(@as(u32, 2), probs[0].line);
        try testing.expectEqual(@as(u32, 4), probs[0].col);
        try testing.expectEqualStrings("E0301", probs[0].code);
        try testing.expectEqual(@as(u8, 0), probs[0].severity);
    }
}

test "runner: non-zero exit code -> failed" {
    if (is_windows) return error.SkipZigTest;
    std.fs.accessAbsolute("/bin/false", .{}) catch return error.SkipZigTest;
    var r = tmpRunner(".", "/bin/false");
    defer r.deinit();
    try r.start(.custom, "");
    try waitDone(&r);
    try testing.expectEqual(TaskStatus.failed, r.status());
}

test "runner: cancel really kills a long-running child" {
    if (is_windows) return error.SkipZigTest;
    var r = tmpRunner(".", "/bin/sleep");
    defer r.deinit();
    try r.start(.custom, "30");
    try testing.expect(r.running());
    _ = r.poll();
    try testing.expect(r.running());
    var timer = try std.time.Timer.start();
    r.cancel();
    try testing.expectEqual(TaskStatus.cancelled, r.status());
    try testing.expect(!r.running());
    try testing.expect(timer.read() < 5 * std.time.ns_per_s);
}

test "runner: missing executable is reported, never crashes" {
    if (is_windows) return error.SkipZigTest;
    var r = tmpRunner(".", "/nonexistent/z-binary-that-does-not-exist");
    defer r.deinit();
    // POSIX reports the exec failure from `wait()`, i.e. during `poll`.
    try r.start(.custom, "");
    try waitDone(&r);
    try testing.expectEqual(TaskStatus.failed, r.status());
    try testing.expect(std.mem.indexOf(u8, r.output(), "cannot start") != null);
}

test "runner: output is capped at 256 KB with a truncation marker" {
    var r = tmpRunner(".", "/bin/echo");
    defer r.deinit();
    const chunk = "x" ** 4096;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        try r.appendOutput(chunk);
    }
    try testing.expect(r.output().len <= max_output);
    try testing.expect(r.truncated);
    try testing.expect(std.mem.indexOf(u8, r.output(), "(truncated)") != null);
    try testing.expect(std.mem.endsWith(u8, r.output(), "xxxx"));
}

test "runner: task kinds build the expected command line" {
    if (is_windows) return error.SkipZigTest;
    var r = tmpRunner(".", "/bin/echo");
    defer r.deinit();
    try r.start(.check, "src/main.z");
    try testing.expect(std.mem.indexOf(u8, r.output(), "$ /bin/echo check src/main.z") != null);
    try waitDone(&r);
    try r.start(.run, "src/main.z");
    try testing.expect(std.mem.indexOf(u8, r.output(), "$ /bin/echo run src/main.z") != null);
    try waitDone(&r);
    try r.start(.@"test", "tests/cases");
    try testing.expect(std.mem.indexOf(u8, r.output(), "$ /bin/echo test tests/cases") != null);
    try waitDone(&r);
    try r.start(.custom, "version --short");
    try testing.expect(std.mem.indexOf(u8, r.output(), "$ /bin/echo version --short") != null);
    try waitDone(&r);
}

test "runner: poll is a no-op when idle" {
    var r = tmpRunner(".", "/bin/echo");
    defer r.deinit();
    try testing.expectEqual(TaskStatus.idle, r.status());
    try testing.expect(!r.poll());
    try testing.expect(!r.running());
    try testing.expectEqual(@as(usize, 0), r.output().len);
}

test "runner: runs the real zig binary and captures its version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const zig = std.fs.selfExePathAlloc(arena.allocator()) catch return error.SkipZigTest;
    _ = zig;
    // `zig version` prints a version string and exits 0.
    const exe = std.process.getEnvVarOwned(arena.allocator(), "ZIG_TEST_EXE") catch "/home/ZLanguage/.toolchain/bin/zig";
    std.fs.accessAbsolute(exe, .{}) catch return error.SkipZigTest;
    var r = tmpRunner(".", exe);
    defer r.deinit();
    try r.start(.custom, "version");
    try waitDone(&r);
    try testing.expectEqual(TaskStatus.ok, r.status());
    try testing.expect(std.mem.indexOf(u8, r.output(), "0.14") != null);
}
