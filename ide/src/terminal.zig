//! Embedded terminal for the Z IDE.
//!
//! A **piped** shell session (`/bin/sh` on POSIX, `cmd.exe` on Windows): output
//! is drained without blocking the UI and input is written line by line.
//!
//! Honest scope: there is no PTY here, so full-screen programs (vim, less), job
//! control, colours and interactive prompts that expect a terminal device will
//! not behave. Plain commands — `zig build`, `git status`, `z check`, `ls` — work
//! and stream their output into the panel. A ConPTY/openpty backend is listed as
//! future work in `docs/ide.md`.
//!
//! OWNER: Lead.

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;

/// Cap for the scrollback buffer (older output is trimmed, a marker stays).
const max_output: usize = 256 * 1024;
const read_chunk: usize = 8192;
const trunc_marker = "...(earlier output trimmed)...\n";

pub const Status = enum { idle, running, exited };

pub const Terminal = struct {
    alloc: std.mem.Allocator,
    cwd: []const u8,
    child: ?std.process.Child = null,
    stdin: ?std.fs.File = null,
    stdout: ?std.fs.File = null,
    stderr: ?std.fs.File = null,
    buf: std.ArrayList(u8),
    status: Status = .idle,
    exit_code: ?u8 = null,
    out_open: bool = true,
    err_open: bool = true,

    pub fn init(alloc: std.mem.Allocator, cwd: []const u8) !Terminal {
        return .{
            .alloc = alloc,
            .cwd = try alloc.dupe(u8, cwd),
            .buf = std.ArrayList(u8).init(alloc),
        };
    }

    pub fn deinit(self: *Terminal) void {
        self.stop();
        self.buf.deinit();
        self.alloc.free(self.cwd);
    }

    /// Start a shell. `shell` may be null for the platform default.
    pub fn start(self: *Terminal, shell: ?[]const u8) !void {
        if (self.status == .running) return;
        self.stopSession();
        self.buf.clearRetainingCapacity();
        self.status = .idle;
        self.exit_code = null;
        self.out_open = true;
        self.err_open = true;

        const argv: []const []const u8 = if (shell) |s|
            &.{s}
        else if (is_windows)
            &.{"cmd.exe"}
        else
            &.{"/bin/sh"};

        var child = std.process.Child.init(argv, self.alloc);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        child.cwd = self.cwd;
        child.spawn() catch |e| {
            try self.append("cannot start the shell: ");
            try self.append(@errorName(e));
            try self.append("\n");
            self.status = .exited;
            return e;
        };
        // Single ownership: the Terminal owns the pipes and closes them; the
        // Child must not close them again in its own cleanup (that would hit
        // `close()` on an already-closed descriptor).
        self.child = child;
        self.stdin = child.stdin;
        self.stdout = child.stdout;
        self.stderr = child.stderr;
        if (self.child) |*c| {
            c.stdin = null;
            c.stdout = null;
            c.stderr = null;
        }
        if (comptime !is_windows) {
            if (self.stdin) |f| setNonBlocking(f.handle);
            if (self.stdout) |f| setNonBlocking(f.handle);
            if (self.stderr) |f| setNonBlocking(f.handle);
        }
        self.status = .running;
        try self.append("$ shell ready (piped session, no PTY)\n");
    }

    /// Drain whatever the shell produced. Returns true when new bytes arrived
    /// (the caller repaints) and false otherwise. Never blocks on POSIX.
    pub fn poll(self: *Terminal) bool {
        if (self.status != .running) return false;
        var got = false;
        if (self.out_open) {
            if (self.stdout) |f| got = self.drain(f, true) or got;
        }
        if (self.err_open) {
            if (self.stderr) |f| got = self.drain(f, false) or got;
        }
        if (!self.out_open and !self.err_open) self.finish();
        return got;
    }

    pub fn send(self: *Terminal, bytes: []const u8) void {
        const f = self.stdin orelse return;
        if (self.status != .running) return;
        _ = f.write(bytes) catch {};
    }

    pub fn sendLine(self: *Terminal, line: []const u8) void {
        if (self.status != .running) return;
        self.send(line);
        self.send(if (is_windows) "\r\n" else "\n");
    }

    pub fn running(self: *const Terminal) bool {
        return self.status == .running;
    }

    pub fn output(self: *const Terminal) []const u8 {
        return self.buf.items;
    }

    pub fn stop(self: *Terminal) void {
        self.closePipes();
        if (self.child) |*c| {
            _ = c.kill() catch {};
            self.child = null;
            self.status = .exited;
        }
        self.status = .exited;
    }

    /// Close every pipe we own (idempotent).
    fn closePipes(self: *Terminal) void {
        if (self.stdin) |f| f.close();
        if (self.stdout) |f| f.close();
        if (self.stderr) |f| f.close();
        self.stdin = null;
        self.stdout = null;
        self.stderr = null;
        self.out_open = false;
        self.err_open = false;
    }

    fn stopSession(self: *Terminal) void {
        self.closePipes();
        if (self.child) |*c| {
            c.stdin = null;
            c.stdout = null;
            c.stderr = null;
            _ = c.wait() catch {};
        }
        self.child = null;
    }

    fn finish(self: *Terminal) void {
        if (self.child) |*c| {
            const term = c.wait() catch null;
            self.child = null;
            self.closePipes();
            if (term) |t| switch (t) {
                .Exited => |code| self.exit_code = code,
                else => {},
            };
        }
        self.status = .exited;
        self.append("\n[process exited]\n") catch {};
    }

    fn drain(self: *Terminal, file: std.fs.File, is_stdout: bool) bool {
        var chunk: [read_chunk]u8 = undefined;
        var got = false;
        while (true) {
            if (comptime is_windows) {
                // No pollable pipes on Windows: a plain read is fine here
                // because the shell keeps stdin open until it exits.
                const n = file.read(&chunk) catch 0;
                if (n == 0) {
                    self.closeStream(is_stdout);
                    return got;
                }
                self.append(chunk[0..n]) catch {};
                got = true;
                return got;
            }
            const n = std.posix.read(file.handle, &chunk) catch |e| switch (e) {
                error.WouldBlock => return got,
                else => {
                    self.closeStream(is_stdout);
                    return got;
                },
            };
            if (n == 0) {
                self.closeStream(is_stdout);
                return got;
            }
            self.append(chunk[0..n]) catch {};
            got = true;
        }
    }

    fn closeStream(self: *Terminal, is_stdout: bool) void {
        if (is_stdout) {
            self.out_open = false;
            if (self.stdout) |f| f.close();
            self.stdout = null;
        } else {
            self.err_open = false;
            if (self.stderr) |f| f.close();
            self.stderr = null;
        }
    }

    fn append(self: *Terminal, bytes: []const u8) !void {
        try self.buf.appendSlice(bytes);
        if (self.buf.items.len <= max_output) return;
        const keep = max_output - trunc_marker.len;
        const drop = self.buf.items.len - keep;
        std.mem.copyForwards(u8, self.buf.items[0..], self.buf.items[drop..]);
        self.buf.shrinkRetainingCapacity(keep);
        std.mem.copyForwards(u8, self.buf.items[0..trunc_marker.len], trunc_marker);
    }
};

fn setNonBlocking(fd: std.posix.fd_t) void {
    if (comptime is_windows) return;
    const raw = std.posix.fcntl(fd, std.posix.F.GETFL, 0) catch return;
    var flags: std.posix.O = @bitCast(@as(u32, @intCast(raw)));
    flags.NONBLOCK = true;
    _ = std.posix.fcntl(fd, std.posix.F.SETFL, @as(u32, @bitCast(flags))) catch {};
}

test "terminal runs a command and captures its output" {
    if (builtin.os.tag == .windows) return; // piped shells differ; skip on CI-less hosts
    const alloc = std.testing.allocator;
    var t = try Terminal.init(alloc, "/tmp");
    defer t.deinit();
    try t.start("/bin/sh");
    try std.testing.expect(t.running());
    t.sendLine("echo zide-terminal-ok");
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        std.time.sleep(10 * std.time.ns_per_ms);
        _ = t.poll();
        if (std.mem.indexOf(u8, t.output(), "zide-terminal-ok") != null) break;
    }
    try std.testing.expect(std.mem.indexOf(u8, t.output(), "zide-terminal-ok") != null);
    t.stop();
}

test "a shell that cannot start never leaves the terminal running" {
    const alloc = std.testing.allocator;
    var t = try Terminal.init(alloc, "/tmp");
    defer t.deinit();
    // Depending on the platform the exec failure surfaces at spawn() or at the
    // first wait(); both must end up "not running" and never crash.
    t.start("/nonexistent/shell-zide") catch {};
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        std.time.sleep(5 * std.time.ns_per_ms);
        _ = t.poll();
        if (!t.running()) break;
    }
    try std.testing.expect(!t.running());
}
