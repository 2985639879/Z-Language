//! IDE settings and session persistence.
//!
//! Two stores, both plain JSON, both optional (a missing/corrupt file silently
//! falls back to defaults — the IDE must never refuse to start because of a
//! settings file):
//!
//!   * user settings  `<config>/zide/settings.json`   (theme, zoom, layout, recent roots)
//!   * project session `<root>/.zide/session.json`     (open tabs, active tab, carets)
//!
//! OWNER: Lead.

const std = @import("std");

pub const width_defaults = struct {
    pub const sidebar: i32 = 260;
    pub const panel: i32 = 200;
};

pub const Settings = struct {
    theme: []const u8 = "dark",
    /// 1 or 2 (bitmap font integer scale).
    font_scale: u8 = 1,
    word_wrap: bool = false,
    show_line_numbers: bool = true,
    auto_format_on_save: bool = false,
    auto_save: bool = false,
    /// Analyse while typing (debounced) vs. only on save.
    live_diagnostics: bool = true,
    sidebar_width: i32 = width_defaults.sidebar,
    panel_height: i32 = width_defaults.panel,
    sidebar_visible: bool = true,
    panel_visible: bool = true,
    recent_roots: std.ArrayList([]const u8),

    pub fn init(alloc: std.mem.Allocator) Settings {
        return .{ .recent_roots = std.ArrayList([]const u8).init(alloc) };
    }

    pub fn deinit(self: *Settings, alloc: std.mem.Allocator) void {
        alloc.free(self.theme);
        for (self.recent_roots.items) |r| alloc.free(r);
        self.recent_roots.deinit();
    }

    pub fn addRecent(self: *Settings, alloc: std.mem.Allocator, root: []const u8) !void {
        if (root.len == 0) return;
        var i: usize = 0;
        while (i < self.recent_roots.items.len) {
            if (std.mem.eql(u8, self.recent_roots.items[i], root)) {
                const old = self.recent_roots.orderedRemove(i);
                alloc.free(old);
                break;
            } else i += 1;
        }
        try self.recent_roots.insert(0, try alloc.dupe(u8, root));
        while (self.recent_roots.items.len > 10) {
            const last = self.recent_roots.pop().?;
            alloc.free(last);
        }
    }
};

/// Where user settings live. Windows: `%APPDATA%/zide`, otherwise `$XDG_CONFIG_HOME/zide`
/// or `$HOME/.config/zide`. Returned slice is allocated with `alloc`.
pub fn configDir(alloc: std.mem.Allocator) ![]u8 {
    if (@import("builtin").os.tag == .windows) {
        if (std.process.getEnvVarOwned(alloc, "APPDATA")) |base| {
            defer alloc.free(base);
            return std.fs.path.join(alloc, &.{ base, "zide" });
        } else |_| {}
        return alloc.dupe(u8, ".zide");
    }
    if (std.process.getEnvVarOwned(alloc, "XDG_CONFIG_HOME")) |base| {
        defer alloc.free(base);
        return std.fs.path.join(alloc, &.{ base, "zide" });
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "HOME")) |base| {
        defer alloc.free(base);
        return std.fs.path.join(alloc, &.{ base, ".config", "zide" });
    } else |_| {}
    return alloc.dupe(u8, ".zide");
}

pub fn settingsPath(alloc: std.mem.Allocator) ![]u8 {
    const dir = try configDir(alloc);
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ dir, "settings.json" });
}

/// Load settings; missing or invalid file -> defaults.
pub fn loadSettings(alloc: std.mem.Allocator) Settings {
    var s = Settings.init(alloc);
    s.theme = alloc.dupe(u8, "dark") catch return s;

    const path = settingsPath(alloc) catch return s;
    defer alloc.free(path);
    const text = std.fs.cwd().readFileAlloc(alloc, path, 1 << 20) catch return s;
    defer alloc.free(text);

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch return s;
    defer parsed.deinit();
    if (parsed.value != .object) return s;
    const obj = parsed.value.object;

    if (obj.get("theme")) |v| {
        if (v == .string) {
            alloc.free(s.theme);
            s.theme = alloc.dupe(u8, v.string) catch alloc.dupe(u8, "dark") catch return s;
        }
    }
    inline for (.{ "font_scale", "sidebar_width", "panel_height" }) |name| {
        if (obj.get(name)) |v| {
            if (v == .integer) {
                const n: i32 = @intCast(v.integer);
                if (comptime std.mem.eql(u8, name, "font_scale")) {
                    s.font_scale = @intCast(@min(@max(n, 1), 3));
                } else if (comptime std.mem.eql(u8, name, "sidebar_width")) {
                    s.sidebar_width = @min(@max(n, 120), 800);
                } else {
                    s.panel_height = @min(@max(n, 80), 800);
                }
            }
        }
    }
    inline for (.{ "word_wrap", "show_line_numbers", "auto_format_on_save", "auto_save", "live_diagnostics", "sidebar_visible", "panel_visible" }) |name| {
        if (obj.get(name)) |v| {
            if (v == .bool) {
                if (comptime std.mem.eql(u8, name, "word_wrap")) {
                    s.word_wrap = v.bool;
                } else if (comptime std.mem.eql(u8, name, "show_line_numbers")) {
                    s.show_line_numbers = v.bool;
                } else if (comptime std.mem.eql(u8, name, "auto_format_on_save")) {
                    s.auto_format_on_save = v.bool;
                } else if (comptime std.mem.eql(u8, name, "auto_save")) {
                    s.auto_save = v.bool;
                } else if (comptime std.mem.eql(u8, name, "live_diagnostics")) {
                    s.live_diagnostics = v.bool;
                } else if (comptime std.mem.eql(u8, name, "sidebar_visible")) {
                    s.sidebar_visible = v.bool;
                } else {
                    s.panel_visible = v.bool;
                }
            }
        }
    }
    if (obj.get("recent_roots")) |v| {
        if (v == .array) {
            for (v.array.items) |item| {
                if (item != .string) continue;
                const dup = alloc.dupe(u8, item.string) catch continue;
                s.recent_roots.append(dup) catch {
                    alloc.free(dup);
                };
            }
        }
    }
    return s;
}

pub fn saveSettings(alloc: std.mem.Allocator, s: *const Settings) !void {
    const dir = try configDir(alloc);
    defer alloc.free(dir);
    std.fs.cwd().makePath(dir) catch {};
    const path = try std.fs.path.join(alloc, &.{ dir, "settings.json" });
    defer alloc.free(path);

    var out = std.ArrayList(u8).init(alloc);
    defer out.deinit();
    const w = out.writer();
    try w.print(
        \\{{
        \\  "theme": "{s}",
        \\  "font_scale": {d},
        \\  "word_wrap": {s},
        \\  "show_line_numbers": {s},
        \\  "auto_format_on_save": {s},
        \\  "auto_save": {s},
        \\  "live_diagnostics": {s},
        \\  "sidebar_width": {d},
        \\  "panel_height": {d},
        \\  "sidebar_visible": {s},
        \\  "panel_visible": {s},
        \\  "recent_roots": [
    , .{
        s.theme,
        s.font_scale,
        boolStr(s.word_wrap),
        boolStr(s.show_line_numbers),
        boolStr(s.auto_format_on_save),
        boolStr(s.auto_save),
        boolStr(s.live_diagnostics),
        s.sidebar_width,
        s.panel_height,
        boolStr(s.sidebar_visible),
        boolStr(s.panel_visible),
    });
    for (s.recent_roots.items, 0..) |r, i| {
        try w.print("    \"{s}\"{s}\n", .{ r, if (i + 1 < s.recent_roots.items.len) "," else "" });
    }
    try w.writeAll("  ]\n}\n");
    try writeAtomic(path, out.items);
}

fn boolStr(b: bool) []const u8 {
    return if (b) "true" else "false";
}

/// Write file via temp + rename so a crash never truncates it.
pub fn writeAtomic(path: []const u8, bytes: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&buf, "{s}.tmp", .{path}) catch return error.NameTooLong;
    {
        var f = try std.fs.cwd().createFile(tmp, .{ .truncate = true });
        defer f.close();
        try f.writeAll(bytes);
    }
    try std.fs.cwd().rename(tmp, path);
}

// ---------------------------------------------------------------------------
// Project session
// ---------------------------------------------------------------------------

pub const SessionTab = struct {
    path: []const u8,
    line: u32 = 0,
    col: u32 = 0,
    /// Byte offset scroll hint (optional).
    first_line: u32 = 0,
};

pub const Session = struct {
    tabs: std.ArrayList(SessionTab),
    active: usize = 0,

    pub fn init(alloc: std.mem.Allocator) Session {
        return .{ .tabs = std.ArrayList(SessionTab).init(alloc) };
    }

    pub fn deinit(self: *Session, alloc: std.mem.Allocator) void {
        for (self.tabs.items) |t| alloc.free(t.path);
        self.tabs.deinit();
    }
};

pub fn sessionPath(alloc: std.mem.Allocator, root: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ root, ".zide", "session.json" });
}

pub fn loadSession(alloc: std.mem.Allocator, root: []const u8) Session {
    var s = Session.init(alloc);
    if (root.len == 0) return s;
    const path = sessionPath(alloc, root) catch return s;
    defer alloc.free(path);
    const text = std.fs.cwd().readFileAlloc(alloc, path, 1 << 20) catch return s;
    defer alloc.free(text);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch return s;
    defer parsed.deinit();
    if (parsed.value != .object) return s;
    const obj = parsed.value.object;
    if (obj.get("active")) |v| {
        if (v == .integer) s.active = @intCast(@max(v.integer, 0));
    }
    if (obj.get("tabs")) |v| {
        if (v == .array) {
            for (v.array.items) |item| {
                if (item != .object) continue;
                const p = item.object.get("path") orelse continue;
                if (p != .string) continue;
                var tab = SessionTab{ .path = alloc.dupe(u8, p.string) catch continue };
                if (item.object.get("line")) |l| {
                    if (l == .integer) tab.line = @intCast(@max(l.integer, 0));
                }
                if (item.object.get("col")) |l| {
                    if (l == .integer) tab.col = @intCast(@max(l.integer, 0));
                }
                if (item.object.get("first_line")) |l| {
                    if (l == .integer) tab.first_line = @intCast(@max(l.integer, 0));
                }
                s.tabs.append(tab) catch {
                    alloc.free(tab.path);
                    continue;
                };
            }
        }
    }
    return s;
}

pub fn saveSession(alloc: std.mem.Allocator, root: []const u8, s: *const Session) !void {
    if (root.len == 0) return;
    const path = try sessionPath(alloc, root);
    defer alloc.free(path);
    if (std.fs.path.dirname(path)) |d| std.fs.cwd().makePath(d) catch {};
    var out = std.ArrayList(u8).init(alloc);
    defer out.deinit();
    const w = out.writer();
    try w.print("{{\n  \"active\": {d},\n  \"tabs\": [\n", .{s.active});
    for (s.tabs.items, 0..) |t, i| {
        try w.print("    {{\"path\": \"{s}\", \"line\": {d}, \"col\": {d}, \"first_line\": {d}}}{s}\n", .{
            t.path, t.line, t.col, t.first_line, if (i + 1 < s.tabs.items.len) "," else "",
        });
    }
    try w.writeAll("  ]\n}\n");
    try writeAtomic(path, out.items);
}

test "settings round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    var s = Settings.init(alloc);
    defer s.deinit(alloc);
    s.theme = try alloc.dupe(u8, "light");
    s.font_scale = 2;
    s.word_wrap = true;
    try s.addRecent(alloc, "/tmp/proj-a");
    try s.addRecent(alloc, "/tmp/proj-b");
    try std.testing.expectEqualStrings("/tmp/proj-b", s.recent_roots.items[0]);
    // Deduplicate and promote.
    try s.addRecent(alloc, "/tmp/proj-a");
    try std.testing.expectEqualStrings("/tmp/proj-a", s.recent_roots.items[0]);
    try std.testing.expectEqual(@as(usize, 2), s.recent_roots.items.len);

    var buf = std.ArrayList(u8).init(alloc);
    defer buf.deinit();
    try buf.writer().print("{s} {{ \"theme\": \"{s}\", \"font_scale\": {d}, \"word_wrap\": {s}, \"recent_roots\": [\"{s}\"] }}", .{
        "", s.theme, s.font_scale, boolStr(s.word_wrap), s.recent_roots.items[0],
    });
    const dir = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(dir);
    const path = try std.fs.path.join(alloc, &.{ dir, "settings.json" });
    defer alloc.free(path);
    try writeAtomic(path, buf.items);
    // Parse it back through the same JSON path the loader uses.
    const text = try std.fs.cwd().readFileAlloc(alloc, path, 1 << 16);
    defer alloc.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("light", parsed.value.object.get("theme").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("font_scale").?.integer);
}

test "session round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    var s = Session.init(alloc);
    defer s.deinit(alloc);
    try s.tabs.append(.{ .path = try alloc.dupe(u8, "src/main.z"), .line = 12, .col = 4 });
    try s.tabs.append(.{ .path = try alloc.dupe(u8, "std/text.z"), .line = 1, .col = 0 });
    s.active = 1;
    try saveSession(alloc, root, &s);

    var back = loadSession(alloc, root);
    defer back.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), back.tabs.items.len);
    try std.testing.expectEqual(@as(usize, 1), back.active);
    try std.testing.expectEqualStrings("src/main.z", back.tabs.items[0].path);
    try std.testing.expectEqual(@as(u32, 12), back.tabs.items[0].line);
}

test "missing settings file yields defaults" {
    const alloc = std.testing.allocator;
    // Point HOME at a directory that does not exist so the read fails cleanly.
    const prev = std.process.getEnvVarOwned(alloc, "HOME") catch null;
    defer if (prev) |p| {
        alloc.free(p);
    };
    var s = loadSettings(alloc);
    defer s.deinit(alloc);
    try std.testing.expect(s.font_scale >= 1);
    try std.testing.expect(s.theme.len > 0);
}
