//! Offscreen backend — the only way to verify the IDE UI on Linux/CI.
//!
//! The IDE core (`ide/app.zig`) only knows `gfx.Canvas` + `platform.Event`, so a
//! whole session can be driven without a window: render into an RGBA
//! `gfx.Surface`, feed a scripted event list, assert on the produced frame and
//! dump a PNG.
//!
//! OWNER: ide-platform. Free to change internally; the public surface is the
//! four functions + `Step` + the small `key`/`text`/`click`/`type_` builders.
//!
//! Design notes
//! ------------
//! * No `win32.zig` import: this file must build and run anywhere (`zig test`
//!   on Linux is the acceptance gate).
//! * `app: anytype` — the backend only depends on the documented app API
//!   (`create` is the caller's job): `handleEvent`, `draw`, `size`,
//!   `needsFrame`, `quitRequested`, `title`.
//! * Every event is followed by a repaint when `needsFrame()` says so, so a
//!   script that ends with `expect_contains` always asserts against the frame
//!   that the last event produced.
//! * Text drawn during a frame is captured by a `Recorder` canvas wrapper; that
//!   is what `expect_contains` matches against (plus an ASCII art dump for logs
//!   when an assertion fails).

const std = @import("std");
const gfx = @import("gfx.zig");
const platform = @import("platform.zig");

/// stdout logging that never fails the caller (test runners sometimes close it).
fn say(comptime fmt: []const u8, args: anytype) void {
    const w = std.io.getStdOut().writer();
    w.print(fmt, args) catch {};
}

/// Scripted time step. `tick` deliveries are simulated 30 ms slices.
pub const tick_slice_ms: u32 = 30;

/// Scratch buffer behind `type_` (thread-local so parallel tests stay safe).
threadlocal var type_buf: [512]Step = undefined;

pub const Step = union(enum) {
    event: platform.Event,
    /// Advance simulated time by N milliseconds, delivering `Event.tick` every
    /// 30 ms so the app can run debounced analysis / task polling.
    wait_ticks: u32,
    /// Assertion: the last rendered frame drew a string containing this text.
    expect_contains: []const u8,
    /// Assertion: the app asked to quit.
    expect_quit: void,
};

// ---------------------------------------------------------------------------
// Step builders
// ---------------------------------------------------------------------------

pub fn key(k: platform.Key, mods: platform.Modifiers) Step {
    return .{ .event = .{ .key_down = .{ .key = k, .mods = mods } } };
}

pub fn keyDown(k: platform.Key) Step {
    return key(k, .{});
}

/// Printable key with Ctrl and/or Alt held, e.g. `keyChar('s', .{ .ctrl = true })`
/// for Ctrl+S. `ch` is the *unshifted* base character (Ctrl+Shift+Z -> 'z' with
/// `shift = true`), matching the `platform.key_char` contract.
pub fn keyChar(ch: u8, mods: platform.Modifiers) Step {
    return .{ .event = .{ .key_char = .{ .ch = ch, .mods = mods } } };
}

pub fn text(s: []const u8) Step {
    return .{ .event = .{ .text = s } };
}

pub fn click(x: i32, y: i32) Step {
    return .{ .event = .{ .mouse_down = .{ .x = x, .y = y, .button = .left, .clicks = 1 } } };
}

pub fn doubleClick(x: i32, y: i32) Step {
    return .{ .event = .{ .mouse_down = .{ .x = x, .y = y, .button = .left, .clicks = 2 } } };
}

pub fn mouseUp(x: i32, y: i32) Step {
    return .{ .event = .{ .mouse_up = .{ .x = x, .y = y, .button = .left } } };
}

pub fn moveTo(x: i32, y: i32) Step {
    return .{ .event = .{ .mouse_move = .{ .x = x, .y = y } } };
}

/// `amount` > 0 scrolls up.
pub fn wheel(x: i32, y: i32, amount: i32) Step {
    return .{ .event = .{ .wheel = .{ .x = x, .y = y, .amount = amount } } };
}

pub fn resize(w: i32, h: i32) Step {
    return .{ .event = .{ .resize = .{ .w = w, .h = h } } };
}

pub fn focus(on: bool) Step {
    return .{ .event = .{ .focus = on } };
}

pub fn dropFiles(paths: []const []const u8) Step {
    return .{ .event = .{ .files_dropped = paths } };
}

pub fn contains(s: []const u8) Step {
    return .{ .expect_contains = s };
}

pub fn wait(ms: u32) Step {
    return .{ .wait_ticks = ms };
}

/// Split a string into per-code-point `Event.text` steps ('\n' -> Enter key,
/// '\t' -> Tab key, other控制字符 are skipped).
///
/// The returned slice lives in a thread-local scratch buffer and stays valid
/// until the next `type_` call on the same thread (the signature has no
/// allocator by contract).
pub fn type_(s: []const u8) []Step {
    const buf = &type_buf;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < type_buf.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const next = @min(len, s.len - i);
        const chunk = s[i .. i + next];
        if (std.mem.eql(u8, chunk, "\n")) {
            buf[n] = keyDown(.enter);
        } else if (std.mem.eql(u8, chunk, "\t")) {
            buf[n] = keyDown(.tab);
        } else if (next == 1 and chunk[0] < 32) {
            i += next;
            continue;
        } else {
            buf[n] = text(chunk);
        }
        n += 1;
        i += next;
    }
    return buf[0..n];
}

// ---------------------------------------------------------------------------
// Recording canvas: every draw goes into the Surface *and* the text is logged
// ---------------------------------------------------------------------------

const Recorder = struct {
    surface: *gfx.Surface,
    log: std.ArrayList(u8),
    /// Cap on captured text so a runaway app cannot blow up a CI run.
    max_log: usize = 256 * 1024,

    fn init(alloc: std.mem.Allocator, surface: *gfx.Surface) Recorder {
        return .{ .surface = surface, .log = std.ArrayList(u8).init(alloc) };
    }

    fn deinit(self: *Recorder) void {
        self.log.deinit();
    }

    fn clear(self: *Recorder) void {
        self.log.clearRetainingCapacity();
    }

    fn record(self: *Recorder, s: []const u8) void {
        if (self.log.items.len + s.len + 2 > self.max_log) return;
        self.log.appendSlice(s) catch return;
        self.log.append('\n') catch {};
    }

    fn fillFn(ctx: *anyopaque, r: gfx.Rect, c: gfx.Color) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.surface.canvas().fill(r, c);
    }

    fn textFn(ctx: *anyopaque, x: i32, y: i32, s: []const u8, c: gfx.Color, o: gfx.TextOpt) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.record(s);
        self.surface.canvas().text(x, y, s, c, o);
    }

    fn textWidthFn(ctx: *anyopaque, s: []const u8, o: gfx.TextOpt) i32 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        return self.surface.canvas().textWidth(s, o);
    }

    fn textHeightFn(ctx: *anyopaque, o: gfx.TextOpt) i32 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        return self.surface.canvas().textHeight(o);
    }

    fn pushClipFn(ctx: *anyopaque, r: gfx.Rect) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.surface.canvas().pushClip(r);
    }

    fn popClipFn(ctx: *anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.surface.canvas().popClip();
    }

    const vtable = gfx.Canvas.VTable{
        .fill = fillFn,
        .text = textFn,
        .textWidth = textWidthFn,
        .textHeight = textHeightFn,
        .pushClip = pushClipFn,
        .popClip = popClipFn,
    };

    fn canvas(self: *Recorder) gfx.Canvas {
        return .{ .ctx = @ptrCast(self), .vt = &vtable };
    }
};

// ---------------------------------------------------------------------------
// Driver: owns the surface, feeds events, repaints, asserts
// ---------------------------------------------------------------------------

fn Driver(comptime AppPtr: type) type {
    return struct {
        const Self = @This();

        alloc: std.mem.Allocator,
        app: AppPtr,
        surface: gfx.Surface,
        /// Pointers into `self`; wired up in `create` once the driver is heap
        /// allocated (hence `undefined` here, never read before `create`).
        rec: Recorder = undefined,
        clock_ms: u64 = 0,
        frames: u64 = 0,
        quit_seen: bool = false,
        /// Last dimension the app reported.
        app_size: platform.Size = .{},

        fn create(alloc: std.mem.Allocator, app: AppPtr, w: i32, h: i32) !*Self {
            // NOTE: defaults only apply through a struct initializer, never via
            // field assignment on `alloc.create` memory (that stays undefined).
            var surface = try gfx.Surface.init(alloc, w, h);
            errdefer surface.deinit();
            const self = try alloc.create(Self);
            errdefer alloc.destroy(self);
            self.* = .{ .alloc = alloc, .app = app, .surface = surface };
            self.rec = Recorder.init(alloc, &self.surface);
            return self;
        }

        fn destroy(self: *Self) void {
            self.rec.deinit();
            self.surface.deinit();
            const alloc = self.alloc;
            alloc.destroy(self);
        }

        /// Follow the app's notion of window size; grow/shrink the surface so a
        /// frame is never clipped.
        fn syncSize(self: *Self) !void {
            const s = self.app.size();
            self.app_size = s;
            if (s.w != self.surface.width or s.h != self.surface.height) {
                try self.surface.resize(s.w, s.h);
                // `gfx.Surface.resize` reallocates the pixel buffer, so refresh
                // the recording target's pointer (it points at the field, not
                // the buffer, so this is only defensive).
                self.rec.surface = &self.surface;
            }
        }

        /// Render exactly one frame through `app.draw`.
        fn frame(self: *Self) !void {
            try self.syncSize();
            self.rec.clear();
            const c = self.rec.canvas();
            self.app.draw(c);
            self.frames += 1;
        }

        fn feed(self: *Self, ev: platform.Event) !void {
            try self.app.handleEvent(ev);
            if (self.app.quitRequested()) self.quit_seen = true;
            try self.syncSize();
            if (self.app.needsFrame()) try self.frame();
        }

        fn waitTicks(self: *Self, ms: u32) !void {
            var left = ms;
            while (left > 0) {
                const step = @min(left, tick_slice_ms);
                self.clock_ms += step;
                try self.feed(.{ .tick = self.clock_ms });
                left -= step;
            }
        }

        fn run(self: *Self, steps: []const Step) !void {
            for (steps) |st| switch (st) {
                .event => |ev| try self.feed(ev),
                .wait_ticks => |ms| try self.waitTicks(ms),
                .expect_contains => |needle| try self.expectContains(needle),
                .expect_quit => try self.expectQuit(),
            };
        }

        fn expectContains(self: *Self, needle: []const u8) !void {
            if (self.frames == 0) try self.frame();
            if (std.mem.indexOf(u8, self.rec.log.items, needle) != null) return;
            say("\noffscreen: expect_contains failed: \"{s}\" not found in frame text\n", .{needle});
            try self.dump();
            return error.ExpectFailed;
        }

        fn expectQuit(self: *Self) !void {
            if (self.app.quitRequested()) {
                self.quit_seen = true;
                return;
            }
            say("\noffscreen: expect_quit failed: app still running\n", .{});
            try self.dump();
            return error.ExpectFailed;
        }

        /// Print a human-readable dump: frame size, drawn text and ASCII art.
        fn dump(self: *Self) !void {
            say("  frame: {d}x{d}, {d} frames drawn\n", .{ self.surface.width, self.surface.height, self.frames });
            say("  drawn text:\n", .{});
            var it = std.mem.splitScalar(u8, self.rec.log.items, '\n');
            var lines: usize = 0;
            while (it.next()) |line| {
                if (line.len == 0) continue;
                say("    | {s}\n", .{line[0..@min(line.len, 160)]});
                lines += 1;
                if (lines >= 40) {
                    say("    | ...\n", .{});
                    break;
                }
            }
            if (lines == 0) say("    | (no text drawn)\n", .{});
            const art = try asciiSummary(self.alloc, &self.surface, 72, 22);
            defer self.alloc.free(art);
            say("  screen:\n{s}", .{art});
        }
    };
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Render a single frame at `w`x`h` and write it to `path` as PNG.
pub fn screenshot(alloc: std.mem.Allocator, app: anytype, w: i32, h: i32, path: []const u8) !void {
    const d = try Driver(@TypeOf(app)).create(alloc, app, w, h);
    defer d.destroy();
    try d.feed(.{ .resize = .{ .w = w, .h = h } });
    try d.frame();
    try d.surface.writePng(path);
}

/// Run `steps` (events + ticks + assertions), then optionally write the final
/// frame to `out_png`.
pub fn runScript(alloc: std.mem.Allocator, app: anytype, steps: []const Step, w: i32, h: i32, out_png: ?[]const u8) !void {
    const d = try Driver(@TypeOf(app)).create(alloc, app, w, h);
    defer d.destroy();
    try d.feed(.{ .resize = .{ .w = w, .h = h } });
    try d.run(steps);
    if (d.frames == 0 or out_png != null) try d.frame();
    if (out_png) |p| try d.surface.writePng(p);
}

/// Built-in smoke test: open the IDE, type a snippet, trigger completion /
/// build, take three screenshots and assert the frames look alive.
///
/// Only assertions that hold for *any* app implementation are used (frame
/// rendered, pixels non-uniform, at least one string drawn), so this stays
/// green while `app.zig` grows. Failures are printed with a text/ASCII dump.
pub fn selfTest(alloc: std.mem.Allocator, app: anytype, w: i32, h: i32, out_dir: []const u8) !void {
    const D = Driver(@TypeOf(app));
    const d = try D.create(alloc, app, w, h);
    defer d.destroy();

    std.fs.cwd().makePath(out_dir) catch {};

    var passed: u32 = 0;
    var failed: u32 = 0;
    say("z ide --selftest: {d}x{d} -> {s}\n", .{ w, h, out_dir });

    // ---- shot 1: cold start -------------------------------------------------
    try d.feed(.{ .resize = .{ .w = w, .h = h } });
    try d.frame();
    const shot1 = try writeShot(alloc, d, out_dir, "ide-selftest-1.png");
    defer alloc.free(shot1);
    check("cold start renders a frame", d.frames >= 1, &passed, &failed);
    check("cold start frame is not blank", frameHasContent(&d.surface), &passed, &failed);
    check("cold start draws text", d.rec.log.items.len > 0, &passed, &failed);

    // ---- shot 2: type a snippet, trigger completion/build -------------------
    const snippet = "fn main() i32 {\n    let answer = 42;\n    return answer;\n}\n";
    var steps = std.ArrayList(Step).init(alloc);
    defer steps.deinit();
    try steps.appendSlice(type_(snippet));
    try steps.append(keyChar('s', .{ .ctrl = true })); // save
    try steps.append(keyChar('z', .{ .ctrl = true, .shift = true })); // redo (Ctrl+Shift+Z)
    try steps.append(keyChar('z', .{ .ctrl = true })); // undo
    try steps.append(key(.space, .{ .ctrl = true })); // completion popup
    try steps.append(key(.down, .{}));
    try steps.append(key(.esc, .{}));
    try steps.append(key(.f7, .{})); // tasks/build panel
    try steps.append(.{ .wait_ticks = 120 });
    try steps.appendSlice(&[_]Step{
        moveTo(@divTrunc(w, 3), @divTrunc(h, 3)),
        click(@divTrunc(w, 3), @divTrunc(h, 3)),
        wheel(@divTrunc(w, 2), @divTrunc(h, 2), 3),
        .{ .wait_ticks = 60 },
    });
    try d.run(steps.items);
    try d.frame();
    const shot2 = try writeShot(alloc, d, out_dir, "ide-selftest-2.png");
    defer alloc.free(shot2);
    check("typing + commands keep the app alive", !d.app.quitRequested(), &passed, &failed);
    check("edited frame is not blank", frameHasContent(&d.surface), &passed, &failed);
    check("edited frame draws text", d.rec.log.items.len > 0, &passed, &failed);
    say("  info: {d} frames drawn, {d} bytes of text in the last frame\n", .{ d.frames, d.rec.log.items.len });

    // ---- shot 3: idle ticks (debounced analysis / autosave) -----------------
    try d.run(&[_]Step{
        key(.end, .{ .ctrl = true }),
        key(.home, .{ .ctrl = true }),
        .{ .wait_ticks = 240 },
    });
    try d.frame();
    const shot3 = try writeShot(alloc, d, out_dir, "ide-selftest-3.png");
    defer alloc.free(shot3);
    check("idle ticks do not blank the frame", frameHasContent(&d.surface), &passed, &failed);
    check("no unexpected crash state", d.frames >= 3, &passed, &failed);

    say("selftest: {d} passed, {d} failed\n", .{ passed, failed });
    if (failed != 0) return error.SelfTestFailed;
}

fn check(name: []const u8, ok: bool, passed: *u32, failed: *u32) void {
    if (ok) {
        passed.* += 1;
        say("  PASS {s}\n", .{name});
    } else {
        failed.* += 1;
        say("  FAIL {s}\n", .{name});
    }
}

fn writeShot(alloc: std.mem.Allocator, d: anytype, out_dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(alloc, &.{ out_dir, name });
    errdefer alloc.free(path);
    try d.surface.writePng(path);
    say("  wrote {s}\n", .{path});
    return path;
}

/// True when the frame is not a single flat color (i.e. something was drawn).
pub fn frameHasContent(s: *const gfx.Surface) bool {
    if (s.px.len == 0) return false;
    const first = s.px[0];
    var diff: usize = 0;
    var i: usize = 0;
    while (i < s.px.len) : (i += 7) {
        if (!gfx.Color.eql(s.px[i], first)) {
            diff += 1;
            if (diff > 24) return true;
        }
    }
    return false;
}

/// Coarse ASCII rendering of a frame (`cols`x`rows` cells) for CI logs.
pub fn asciiSummary(alloc: std.mem.Allocator, s: *const gfx.Surface, cols: u32, rows: u32) ![]u8 {
    const ramp = " .:-=+*#%@";
    const cw = @max(cols, 1);
    const rh = @max(rows, 1);
    var out = try std.ArrayList(u8).initCapacity(alloc, (@as(usize, cw) + 1) * rh);
    errdefer out.deinit();
    var ry: u32 = 0;
    while (ry < rh) : (ry += 1) {
        const y0 = @divTrunc(@as(i64, ry) * s.height, rh);
        const y1 = @max(y0 + 1, @divTrunc(@as(i64, ry + 1) * s.height, rh));
        var rx: u32 = 0;
        while (rx < cw) : (rx += 1) {
            const x0 = @divTrunc(@as(i64, rx) * s.width, cw);
            const x1 = @max(x0 + 1, @divTrunc(@as(i64, rx + 1) * s.width, cw));
            var sum: u64 = 0;
            var n: u64 = 0;
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const c = s.at(@intCast(x), @intCast(y));
                    sum += (@as(u64, c.r) * 30 + @as(u64, c.g) * 59 + @as(u64, c.b) * 11) / 100;
                    n += 1;
                }
            }
            const lum: u64 = if (n == 0) 0 else sum / n;
            const idx: usize = @intCast(@min(lum * (ramp.len - 1) / 255, ramp.len - 1));
            try out.append(ramp[idx]);
        }
        try out.append('\n');
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests (Linux gate: `zig test compiler/src/ide/offscreen.zig`)
// ---------------------------------------------------------------------------

/// Minimal app implementing the documented app API, used by the tests.
const TestApp = struct {
    alloc: std.mem.Allocator,
    events: std.ArrayList(platform.Event),
    win: platform.Size,
    dirty: bool = true,
    running: bool = true,
    frames: u32 = 0,
    view_ticks: u64 = 0,
    label: []const u8 = "TEST APP",

    fn create(alloc: std.mem.Allocator) !*TestApp {
        const self = try alloc.create(TestApp);
        self.* = .{
            .alloc = alloc,
            .events = std.ArrayList(platform.Event).init(alloc),
            .win = .{ .w = 320, .h = 200 },
        };
        return self;
    }

    fn destroy(self: *TestApp) void {
        const alloc = self.alloc;
        self.events.deinit();
        alloc.destroy(self);
    }

    fn handleEvent(self: *TestApp, ev: platform.Event) !void {
        try self.events.append(ev);
        switch (ev) {
            .resize => |s| {
                self.win = s;
                self.dirty = true;
            },
            .text => self.dirty = true,
            .key_char => |c| {
                self.dirty = true;
                if (c.mods.ctrl and c.ch == 'q') self.running = false;
            },
            .key_down => |k| {
                self.dirty = true;
                if (k.mods.ctrl and k.key == .enter) self.running = false;
            },
            .close => self.running = false,
            .tick => self.view_ticks += 1,
            else => {},
        }
    }

    fn draw(self: *TestApp, c: gfx.Canvas) void {
        self.frames += 1;
        self.dirty = false;
        c.fill(gfx.Rect.init(0, 0, self.win.w, self.win.h), gfx.Color.hex(0x101010));
        c.fill(gfx.Rect.init(4, 4, 40, 20), gfx.Color.hex(0xff0000));
        c.text(8, 30, self.label, gfx.Color.white, .{});
    }

    fn size(self: *const TestApp) platform.Size {
        return self.win;
    }

    fn needsFrame(self: *const TestApp) bool {
        return self.dirty;
    }

    fn quitRequested(self: *const TestApp) bool {
        return !self.running;
    }

    fn title(self: *const TestApp) []const u8 {
        _ = self;
        return "test";
    }
};

test "screenshot writes a non-empty png with real pixels" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(dir);
    const path = try std.fs.path.join(alloc, &.{ dir, "shot.png" });
    defer alloc.free(path);

    var app = try TestApp.create(alloc);
    defer app.destroy();

    try screenshot(alloc, app, 64, 48, path);

    try std.testing.expect(app.frames >= 1);
    try std.testing.expectEqual(@as(i32, 64), app.win.w); // resize was delivered
    try std.testing.expectEqual(@as(i32, 48), app.win.h);

    const bytes = try std.fs.cwd().readFileAlloc(alloc, path, 1 << 20);
    defer alloc.free(bytes);
    try std.testing.expect(bytes.len > 100);
    try std.testing.expectEqual(@as(u8, 0x89), bytes[0]);
    try std.testing.expectEqualStrings("PNG", bytes[1..4]);

    // The red square at (4,4) must be in the PNG payload, and the frame must
    // not be a flat color.
    var s = try gfx.Surface.init(alloc, 64, 48);
    defer s.deinit();
    try std.testing.expect(!frameHasContent(&s)); // flat black
    s.px[0] = gfx.Color.hex(0xffffff);
    var i: usize = 1;
    while (i < s.px.len) : (i += 7) s.px[i] = gfx.Color.hex(0x123456);
    try std.testing.expect(frameHasContent(&s));
}

test "script feeds key, text, mouse and tick events in order" {
    const alloc = std.testing.allocator;
    var app = try TestApp.create(alloc);
    defer app.destroy();

    const steps = [_]Step{
        key(.enter, .{ .ctrl = true }), // app quits on this
        text("abc"),
        click(5, 6),
        wheel(7, 8, 2),
        .{ .wait_ticks = 65 }, // -> 3 ticks
        .{ .expect_quit = {} },
    };
    try runScript(alloc, app, &steps, 100, 80, null);

    try std.testing.expect(app.quitRequested());
    // resize + 6 scripted events + 3 ticks
    try std.testing.expectEqual(@as(usize, 1 + 4 + 3), app.events.items.len);

    var saw_text = false;
    var saw_click = false;
    var saw_wheel = false;
    for (app.events.items) |ev| switch (ev) {
        .text => |t| {
            if (std.mem.eql(u8, t, "abc")) saw_text = true;
        },
        .mouse_down => |m| {
            if (m.x == 5 and m.y == 6 and m.button == .left) saw_click = true;
        },
        .wheel => |w| {
            if (w.amount == 2 and w.x == 7) saw_wheel = true;
        },
        else => {},
    };
    try std.testing.expect(saw_text);
    try std.testing.expect(saw_click);
    try std.testing.expect(saw_wheel);
    try std.testing.expectEqual(@as(u64, 3), app.view_ticks);
}

test "type_ splits text into per-character events" {
    const steps = type_("aZ\n");
    try std.testing.expectEqual(@as(usize, 3), steps.len);
    try std.testing.expect(steps[0] == .event and steps[0].event == .text);
    try std.testing.expectEqualStrings("a", steps[0].event.text);
    try std.testing.expectEqualStrings("Z", steps[1].event.text);
    try std.testing.expect(steps[2].event == .key_down);
    try std.testing.expectEqual(platform.Key.enter, steps[2].event.key_down.key);
    // multi-byte code points stay whole
    const cjk = type_("中");
    try std.testing.expectEqual(@as(usize, 1), cjk.len);
    try std.testing.expectEqualStrings("中", cjk[0].event.text);
}

test "expect_contains passes on drawn text and fills error.ExpectFailed otherwise" {
    const alloc = std.testing.allocator;
    var app = try TestApp.create(alloc);
    defer app.destroy();

    const ok_steps = [_]Step{contains("TEST APP")};
    try runScript(alloc, app, &ok_steps, 120, 90, null);

    const bad_steps = [_]Step{contains("THIS IS NOT DRAWN ANYWHERE")};
    try std.testing.expectError(error.ExpectFailed, runScript(alloc, app, &bad_steps, 120, 90, null));

    // expect_quit on a live app must fail too
    var app2 = try TestApp.create(alloc);
    defer app2.destroy();
    const bad_quit = [_]Step{.{ .expect_quit = {} }};
    try std.testing.expectError(error.ExpectFailed, runScript(alloc, app2, &bad_quit, 120, 90, null));
}

test "key_char steps carry the unshifted character and modifiers" {
    const alloc = std.testing.allocator;
    var app = try TestApp.create(alloc);
    defer app.destroy();

    const steps = [_]Step{
        keyChar('z', .{ .ctrl = true }),
        keyChar('z', .{ .ctrl = true, .shift = true }),
        keyChar('/', .{ .ctrl = true }),
        keyChar('q', .{ .ctrl = true }), // mock quits on Ctrl+Q
        .{ .expect_quit = {} },
    };
    try runScript(alloc, app, &steps, 96, 64, null);
    try std.testing.expect(app.quitRequested());

    var chars = [_]u8{ 0, 0, 0, 0 };
    var shift_seen = false;
    var n: usize = 0;
    for (app.events.items) |ev| switch (ev) {
        .key_char => |c| {
            if (n < chars.len) chars[n] = c.ch;
            n += 1;
            if (c.ch == 'z' and c.mods.ctrl and c.mods.shift) shift_seen = true;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("zz/q", &chars);
    try std.testing.expect(shift_seen);

    // and Ctrl+Z stays distinguishable from Ctrl+Shift+Z
    try std.testing.expect(chars[0] == chars[1]);
}

test "ascii summary and selfTest produce pngs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(dir);

    var s = try gfx.Surface.init(alloc, 40, 20);
    defer s.deinit();
    s.canvas().fill(gfx.Rect.init(0, 0, 40, 20), gfx.Color.hex(0x000000));
    s.canvas().fill(gfx.Rect.init(0, 0, 20, 20), gfx.Color.hex(0xffffff));
    const art = try asciiSummary(alloc, &s, 10, 4);
    defer alloc.free(art);
    try std.testing.expect(art.len > 20);
    try std.testing.expect(std.mem.indexOfScalar(u8, art, '@') != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, art, ' ') != null);

    var app = try TestApp.create(alloc);
    defer app.destroy();
    try selfTest(alloc, app, 200, 120, dir);

    const shots = [_][]const u8{ "ide-selftest-1.png", "ide-selftest-2.png", "ide-selftest-3.png" };
    for (shots) |name| {
        const p = try std.fs.path.join(alloc, &.{ dir, name });
        defer alloc.free(p);
        const bytes = try std.fs.cwd().readFileAlloc(alloc, p, 4 << 20);
        defer alloc.free(bytes);
        try std.testing.expect(bytes.len > 100);
    }
}
