//! Z IDE application core — layout, focus, commands, key bindings and panels.
//!
//! The IDE is **immediate mode**: `draw()` lays out the frame, hands a
//! `widgets.Mouse` snapshot to each control, and applies the hits it gets back
//! at the end of the frame (so a click that opens a file never draws stale
//! chrome). Backends only feed `platform.Event`s, hand over a `gfx.Canvas` and
//! repaint while `needsFrame()` is true.
//!
//! OWNER: Lead.

const std = @import("std");
const builtin = @import("builtin");
const gfx = @import("gfx.zig");
const theme_mod = @import("theme.zig");
const platform = @import("platform.zig");
const widgets = @import("widgets.zig");
const cmds = @import("commands.zig");
const sess = @import("session.zig");
const buffer_mod = @import("buffer.zig");
const editor_mod = @import("editor.zig");
const lang = @import("langsrv").lang;
const project_mod = @import("project.zig");
const tasks_mod = @import("tasks.zig");
const terminal_mod = @import("terminal.zig");

const Buffer = buffer_mod.Buffer;
const Pos = buffer_mod.Pos;
const Editor = editor_mod.Editor;
const Rect = gfx.Rect;
const Color = gfx.Color;
const Theme = theme_mod.Theme;

pub const version = "0.1.0";

const metrics = @import("metrics.zig");

// Every chrome surface takes its size from `metrics.zig` — one grid, one bar
// height, one text baseline rule.
const bar_h = metrics.bar_h;
const row_h = metrics.row_h;
const compact_row_h = metrics.compact_row_h;
const status_h = metrics.bar_h;
const tab_h = metrics.bar_h;
const panel_head_h = metrics.bar_h;
const crumb_h = metrics.breadcrumb_h;
const scrollbar_w = metrics.scrollbar_w;
const pad = metrics.pad;

pub const Options = struct {
    /// Project directory ("" = single-file mode).
    root: []const u8 = "",
    /// Files opened at startup (absolute or root-relative).
    files: []const []const u8 = &.{},
    theme: []const u8 = "dark",
    size: platform.Size = .{ .w = 1280, .h = 800 },
    services: platform.Services = .{},
    headless: bool = false,
    /// Read/write `settings.json` and the per-project session file.
    persist: bool = true,
};

const Focus = enum { editor, explorer, panel, find };

const PanelKind = enum { problems, output, terminal };

const Overlay = enum { none, palette, quick_open, goto_line, symbols, find_in_files, shortcuts, about, confirm_quit };

// ---------------------------------------------------------------------------
// Editable text field used by the find bar and the overlay prompts
// ---------------------------------------------------------------------------
const Field = struct {
    text: std.ArrayList(u8),
    caret: usize = 0,

    fn init(alloc: std.mem.Allocator) Field {
        return .{ .text = std.ArrayList(u8).init(alloc) };
    }
    fn deinit(self: *Field) void {
        self.text.deinit();
    }
    fn set(self: *Field, s: []const u8) !void {
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(s);
        self.caret = self.text.items.len;
    }
    fn insert(self: *Field, s: []const u8) !void {
        try self.text.insertSlice(self.caret, s);
        self.caret += s.len;
    }
    fn backspace(self: *Field) void {
        if (self.caret == 0) return;
        _ = self.text.orderedRemove(self.caret - 1);
        self.caret -= 1;
    }
    fn delete(self: *Field) void {
        if (self.caret >= self.text.items.len) return;
        _ = self.text.orderedRemove(self.caret);
    }
    fn items(self: *const Field) []const u8 {
        return self.text.items;
    }
};

// ---------------------------------------------------------------------------
// Documents
// ---------------------------------------------------------------------------
const Doc = struct {
    buf: Buffer,
    ed: Editor,
    arena: std.heap.ArenaAllocator,
    an: ?lang.Analysis = null,
    an_version: u64 = std.math.maxInt(u64),
    dirty_tick: u64 = 0,

    fn deinit(self: *Doc) void {
        self.arena.deinit();
        self.ed.deinit();
        self.buf.deinit();
    }
    fn name(self: *const Doc) []const u8 {
        if (self.buf.path.len == 0) return "untitled";
        return std.fs.path.basename(self.buf.path);
    }
    fn analysis(self: *Doc) ?*const lang.Analysis {
        if (self.an) |*a| return a;
        return null;
    }
};

/// Right-click menu: which surface it belongs to and where it popped up.
const CtxMenu = struct {
    x: i32,
    y: i32,
    surface: enum { editor, tree, problems, output },
};

const Row = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
    depth: u16,
    expanded: bool,
    mark: widgets.GitMark,
};

const Problem = struct {
    path: []const u8,
    line: u32,
    col: u32,
    sev: widgets.Severity,
    code: []const u8,
    msg: []const u8,
};

pub const App = struct {
    alloc: std.mem.Allocator,
    settings: sess.Settings,
    th: Theme,
    win: platform.Size,
    services: platform.Services,
    headless: bool,
    persist: bool,

    // documents
    docs: std.ArrayList(Doc),
    active: usize = 0,
    untitled_seq: u32 = 0,

    // project
    root: []const u8 = "",
    proj: ?project_mod.Project = null,
    rows: std.ArrayList(Row),
    expanded: std.StringHashMap(void),
    tree_sel: usize = 0,
    tree_first: i32 = 0,
    sidebar_visible: bool = true,
    sidebar_width: i32 = 260,
    git: std.StringHashMap(widgets.GitMark),

    // language services
    analyzer: lang.Analyzer = undefined,
    analyzer_ready: bool = false,
    /// Absolute path of the `zide` binary; task runner spawns the *toolchain*
    /// binary next to it (`z`/`z.exe`), not itself.
    self_exe: []const u8 = "",
    tool_exe: []const u8 = "",

    // layout / focus
    focus: Focus = .editor,
    panel: PanelKind = .problems,
    panel_visible: bool = true,
    panel_height: i32 = 200,
    problems_first: i32 = 0,
    problems_sel: usize = 0,
    output_first: i32 = 0,

    // widget interaction state
    mouse: widgets.Mouse = .{},
    tab_state: widgets.TabState = .{},
    tree_state: widgets.TreeState = .{},
    menu_state: widgets.MenuState = .{},
    list_state: widgets.ListState = .{},
    list_state2: widgets.ListState = .{},
    palette_state: widgets.PaletteState = .{},
    modal_state: widgets.ModalState = .{},
    output_scroll: widgets.ScrollState = .{},
    side_scroll: widgets.ScrollState = .{},
    problem_scroll: widgets.ScrollState = .{},
    split_side: widgets.SplitState = .{},
    split_panel: widgets.SplitState = .{},
    /// Last document position the pointer hovered (mouse-driven hover).
    hover_pos: ?Pos = null,
    /// Sidebar header refresh button (hit box cached while drawing).
    sidebar_refresh_hit: Rect = .{},
    /// Status-bar segment hit boxes (filled while drawing, used by clicks).
    status_hits: [12]Rect = [_]Rect{.{}} ** 12,
    status_cmds: [12]?cmds.Command = [_]?cmds.Command{null} ** 12,
    status_hit_count: usize = 0,
    /// Right-click context menu (editor / explorer / problems).
    ctx: ?CtxMenu = null,
    ctx_state: widgets.MenuState = .{},
    /// Horizontal scroll of the tab strip when tabs overflow.
    tabs_scroll: i32 = 0,
    /// Total width of all tabs (for scroll clamping), cached while drawing.
    tabs_total_width: i32 = 0,
    last_click_ms: u64 = 0,

    // overlays
    overlay: Overlay = .none,
    overlay_field: Field,
    overlay_sel: i32 = 0,
    overlay_scroll: i32 = 0,
    confirm_msg: std.ArrayList(u8),

    // find bar
    find_open: bool = false,
    find_replace_mode: bool = false,
    find_field: Field,
    replace_field: Field,
    find_case: bool = false,

    // problems / output / toast
    problems: std.ArrayList(Problem),
    problems_arena: std.heap.ArenaAllocator,
    output: std.ArrayList(u8),
    output_lines: std.ArrayList([]const u8),
    toast: std.ArrayList(u8),
    toast_kind: widgets.ToastKind = .info,
    toast_until: u64 = 0,

    // terminal (piped shell)
    term: ?terminal_mod.Terminal = null,
    term_input: Field = undefined,
    term_started: bool = false,

    // tasks
    runner: ?tasks_mod.Runner = null,
    task_status: tasks_mod.TaskStatus = .idle,

    // frame bookkeeping
    tick: u64 = 0,
    frame_dirty: bool = true,
    frame_count: u64 = 0,
    running: bool = true,
    quit_armed: bool = false,
    title_buf: std.ArrayList(u8),
    status_msg: std.ArrayList(u8),

    // -----------------------------------------------------------------------
    // Lifecycle
    // -----------------------------------------------------------------------

    pub fn create(alloc: std.mem.Allocator, opts: Options) !*App {
        var settings = if (opts.persist) sess.loadSettings(alloc) else blk: {
            var s = sess.Settings.init(alloc);
            s.theme = try alloc.dupe(u8, "dark");
            break :blk s;
        };
        errdefer settings.deinit(alloc);
        if (opts.theme.len > 0 and !std.mem.eql(u8, opts.theme, settings.theme)) {
            alloc.free(settings.theme);
            settings.theme = try alloc.dupe(u8, opts.theme);
        }

        const self = try alloc.create(App);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .settings = settings,
            .th = Theme.byName(settings.theme) orelse Theme.dark(),
            .win = opts.size,
            .services = opts.services,
            .headless = opts.headless,
            .persist = opts.persist,
            .docs = std.ArrayList(Doc).init(alloc),
            .rows = std.ArrayList(Row).init(alloc),
            .expanded = std.StringHashMap(void).init(alloc),
            .git = std.StringHashMap(widgets.GitMark).init(alloc),
            .overlay_field = Field.init(alloc),
            .confirm_msg = std.ArrayList(u8).init(alloc),
            .find_field = Field.init(alloc),
            .replace_field = Field.init(alloc),
            .term_input = Field.init(alloc),
            .problems = std.ArrayList(Problem).init(alloc),
            .problems_arena = std.heap.ArenaAllocator.init(alloc),
            .output = std.ArrayList(u8).init(alloc),
            .output_lines = std.ArrayList([]const u8).init(alloc),
            .toast = std.ArrayList(u8).init(alloc),
            .title_buf = std.ArrayList(u8).init(alloc),
            .status_msg = std.ArrayList(u8).init(alloc),
            .sidebar_width = settings.sidebar_width,
            .panel_height = settings.panel_height,
            .sidebar_visible = settings.sidebar_visible,
            .panel_visible = settings.panel_visible,
            .analyzer = lang.Analyzer.init(alloc, ""),
        };
        self.analyzer_ready = true;
        try self.title_buf.appendSlice("Z IDE");

        if (opts.root.len > 0) try self.openRoot(opts.root);

        for (opts.files) |f| {
            self.openStartupFile(f) catch |e| {
                try self.setStatus("cannot open {s}: {s}", .{ f, @errorName(e) });
            };
        }

        if (self.persist and self.root.len > 0 and opts.files.len == 0) {
            var s = sess.loadSession(alloc, self.root);
            defer s.deinit(alloc);
            for (s.tabs.items) |t| {
                const abs = if (std.fs.path.isAbsolute(t.path))
                    try alloc.dupe(u8, t.path)
                else
                    try std.fs.path.join(alloc, &.{ self.root, t.path });
                defer alloc.free(abs);
                self.openPath(abs) catch continue;
                const d = &self.docs.items[self.docs.items.len - 1];
                d.ed.setCursor(&d.buf, .{ .line = t.line, .col = t.col });
                d.ed.revealPos(&d.buf, .{ .line = t.line, .col = t.col });
            }
            if (s.tabs.items.len > 0) self.active = @min(s.active, self.docs.items.len - 1);
        }

        if (self.docs.items.len == 0) try self.newUntitled();
        // Tasks must run the *toolchain* binary that ships next to the IDE
        // (`z` / `z.exe` in the same directory), not whatever `z` is on PATH.
        self.self_exe = std.fs.selfExePathAlloc(alloc) catch try alloc.dupe(u8, "zide");
        self.tool_exe = toolPathNear(alloc, self.self_exe) catch try alloc.dupe(u8, "z");
        self.runner = tasks_mod.Runner.init(alloc, if (self.root.len > 0) self.root else ".", self.tool_exe);
        self.term = terminal_mod.Terminal.init(alloc, if (self.root.len > 0) self.root else ".") catch null;
        self.updateTitle();
        self.frame_dirty = true;
        return self;
    }

    pub fn destroy(self: *App) void {
        self.saveSessionFile();
        if (self.runner) |*r| r.deinit();
        for (self.docs.items) |*d| d.deinit();
        self.docs.deinit();
        if (self.proj) |*p| p.deinit();
        for (self.rows.items) |r| {
            self.alloc.free(r.path);
            self.alloc.free(r.name);
        }
        self.rows.deinit();
        var it = self.expanded.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.expanded.deinit();
        var git_it = self.git.keyIterator();
        while (git_it.next()) |k| self.alloc.free(k.*);
        self.git.deinit();
        self.problems.deinit();
        self.problems_arena.deinit();
        self.output.deinit();
        self.output_lines.deinit();
        self.toast.deinit();
        self.status_msg.deinit();
        self.overlay_field.deinit();
        self.confirm_msg.deinit();
        self.find_field.deinit();
        self.replace_field.deinit();
        self.term_input.deinit();
        if (self.term) |*t| t.deinit();
        self.title_buf.deinit();
        self.alloc.free(self.root);
        self.settings.deinit(self.alloc);
        self.analyzer.deinit();
        const alloc = self.alloc;
        alloc.free(self.self_exe);
        alloc.free(self.tool_exe);
        alloc.destroy(self);
    }

    // -----------------------------------------------------------------------
    // Backend API
    // -----------------------------------------------------------------------

    pub fn size(self: *const App) platform.Size {
        return self.win;
    }

    pub fn needsFrame(self: *const App) bool {
        return self.frame_dirty;
    }

    pub fn quitRequested(self: *const App) bool {
        return !self.running;
    }

    pub fn title(self: *const App) []const u8 {
        return self.title_buf.items;
    }

    // -----------------------------------------------------------------------
    // Documents
    // -----------------------------------------------------------------------

    fn newUntitled(self: *App) !void {
        self.untitled_seq += 1;
        const name = try std.fmt.allocPrint(self.alloc, "untitled-{d}.z", .{self.untitled_seq});
        defer self.alloc.free(name);
        var buf = try Buffer.fromText(self.alloc, name, "");
        errdefer buf.deinit();
        var ed = try Editor.init(self.alloc);
        errdefer ed.deinit();
        ed.setBuffer(&buf);
        try self.docs.append(.{ .buf = buf, .ed = ed, .arena = std.heap.ArenaAllocator.init(self.alloc) });
        self.active = self.docs.items.len - 1;
        self.analyzeDoc(self.active, true);
    }

    /// Open a path given on the command line: try it as-is (absolute or
    /// cwd-relative) first, then relative to the project root.
    fn openStartupFile(self: *App, f: []const u8) !void {
        if (std.fs.cwd().realpathAlloc(self.alloc, f)) |abs| {
            defer self.alloc.free(abs);
            return self.openPath(abs);
        } else |_| {}
        if (self.root.len > 0) {
            const joined = try std.fs.path.join(self.alloc, &.{ self.root, f });
            defer self.alloc.free(joined);
            if (std.fs.cwd().realpathAlloc(self.alloc, joined)) |abs| {
                defer self.alloc.free(abs);
                return self.openPath(abs);
            } else |_| {}
        }
        return self.openPath(f);
    }

    pub fn openPath(self: *App, path: []const u8) !void {
        for (self.docs.items, 0..) |*d, i| {
            if (d.buf.path.len > 0 and std.mem.eql(u8, d.buf.path, path)) {
                self.active = i;
                self.frame_dirty = true;
                return;
            }
        }
        var buf = try Buffer.loadFile(self.alloc, path);
        errdefer buf.deinit();
        var ed = try Editor.init(self.alloc);
        errdefer ed.deinit();
        ed.setBuffer(&buf);
        try self.docs.append(.{ .buf = buf, .ed = ed, .arena = std.heap.ArenaAllocator.init(self.alloc) });
        self.active = self.docs.items.len - 1;
        self.analyzeDoc(self.active, true);
        self.saveSessionFile();
        self.frame_dirty = true;
    }

    fn activeDoc(self: *App) *Doc {
        if (self.active >= self.docs.items.len) self.active = 0;
        return &self.docs.items[self.active];
    }

    fn closeDoc(self: *App, index: usize) void {
        if (index >= self.docs.items.len) return;
        var d = self.docs.orderedRemove(index);
        d.deinit();
        if (self.docs.items.len == 0) {
            self.newUntitled() catch {};
        }
        if (self.active >= self.docs.items.len) self.active = self.docs.items.len - 1;
        self.saveSessionFile();
        self.frame_dirty = true;
    }

    fn saveDoc(self: *App, index: usize, force_dialog: bool) !void {
        if (index >= self.docs.items.len) return;
        const d = &self.docs.items[index];
        if (d.buf.path.len == 0 or force_dialog) {
            const suggested = if (d.buf.path.len == 0) "untitled.z" else std.fs.path.basename(d.buf.path);
            const chosen = self.services.saveFile(self.alloc, "Save file", suggested) orelse {
                try self.setStatus("save cancelled", .{});
                return;
            };
            defer self.alloc.free(chosen);
            try d.buf.setPath(chosen);
        }
        if (self.settings.auto_format_on_save) self.formatDoc(index);
        if (self.headless) {
            // Scripted/CI runs (--selftest, --screenshot) must have no side
            // effects on disk: pretend the save succeeded and drop the dirty bit.
            d.buf.dirty = false;
            self.analyzeDoc(index, true);
            try self.setStatus("headless: '{s}' not written to disk", .{d.name()});
            return;
        }
        d.buf.saveFile() catch |e| {
            try self.setStatus("save failed: {s}", .{@errorName(e)});
            return;
        };
        self.analyzeDoc(index, true);
        self.saveSessionFile();
        try self.showToast(.ok, "saved {s}", .{d.buf.path});
        self.updateTitle();
    }

    // -----------------------------------------------------------------------
    // Analysis
    // -----------------------------------------------------------------------

    fn analyzeDoc(self: *App, index: usize, force: bool) void {
        if (index >= self.docs.items.len) return;
        if (!self.analyzer_ready) return;
        const d = &self.docs.items[index];
        if (!force and d.an_version == d.buf.version) return;
        d.arena.deinit();
        d.arena = std.heap.ArenaAllocator.init(self.alloc);
        const arena = d.arena.allocator();
        const text = d.buf.textAlloc(arena) catch return;
        d.an = lang.Analyzer.analyze(&self.analyzer, arena, d.buf.path, text) catch null;
        d.an_version = d.buf.version;
        self.rebuildProblems();
        self.frame_dirty = true;
    }

    fn analyzeActive(self: *App, force: bool) void {
        self.analyzeDoc(self.active, force);
    }

    fn rebuildProblems(self: *App) void {
        self.problems_arena.deinit();
        self.problems_arena = std.heap.ArenaAllocator.init(self.alloc);
        const arena = self.problems_arena.allocator();
        self.problems.clearRetainingCapacity();

        if (self.runner) |*r| {
            for (r.problems()) |p| {
                const sev: widgets.Severity = switch (p.severity) {
                    0 => .err,
                    1 => .warn,
                    else => .info,
                };
                self.problems.append(.{
                    .path = arena.dupe(u8, p.path) catch continue,
                    .line = p.line,
                    .col = p.col,
                    .sev = sev,
                    .code = arena.dupe(u8, p.code) catch continue,
                    .msg = arena.dupe(u8, p.message) catch continue,
                }) catch {};
            }
        }
        for (self.docs.items) |*d| {
            const an = d.an orelse continue;
            for (an.diags) |dg| {
                // A task (z check) usually reports the same diagnostic; keep one.
                if (self.problems.items.len > 0) {
                    var dup = false;
                    for (self.problems.items) |existing| {
                        if (existing.line == dg.line and existing.col == dg.col and
                            std.mem.eql(u8, existing.code, dg.code)) dup = true;
                    }
                    if (dup) continue;
                }
                const sev: widgets.Severity = switch (dg.severity) {
                    .err => .err,
                    .warning => .warn,
                    .note => .info,
                };
                self.problems.append(.{
                    .path = arena.dupe(u8, d.buf.path) catch continue,
                    .line = dg.line,
                    .col = dg.col,
                    .sev = sev,
                    .code = arena.dupe(u8, dg.code) catch continue,
                    .msg = arena.dupe(u8, dg.message) catch continue,
                }) catch {};
            }
        }
        if (self.problems_sel >= self.problems.items.len) {
            self.problems_sel = if (self.problems.items.len > 0) self.problems.items.len - 1 else 0;
        }
    }

    fn counts(self: *const App) struct { err: usize, warn: usize } {
        var e: usize = 0;
        var w: usize = 0;
        for (self.problems.items) |p| switch (p.sev) {
            .err => e += 1,
            .warn => w += 1,
            else => {},
        };
        return .{ .err = e, .warn = w };
    }

    // -----------------------------------------------------------------------
    // Project
    // -----------------------------------------------------------------------

    fn openRoot(self: *App, root: []const u8) !void {
        if (self.proj) |*p| {
            p.deinit();
            self.proj = null;
        }
        self.alloc.free(self.root);
        self.root = std.fs.cwd().realpathAlloc(self.alloc, root) catch try self.alloc.dupe(u8, root);
        self.proj = project_mod.Project.open(self.alloc, root) catch |e| {
            try self.setStatus("cannot open folder: {s}", .{@errorName(e)});
            return;
        };
        try self.settings.addRecent(self.alloc, root);
        if (self.analyzer_ready) self.analyzer.deinit();
        self.analyzer = lang.Analyzer.init(self.alloc, self.root);
        self.analyzer_ready = true;
        // The analyzer may hand back results it owns (its cache); after a rebuild
        // every doc's analysis must be considered stale, otherwise we would read
        // freed memory while drawing.
        for (self.docs.items) |*d| {
            d.an = null;
            d.an_version = std.math.maxInt(u64);
        }
        self.analyzeActive(true);
        try self.rebuildRows();
        self.refreshGit();
        const n = if (self.proj) |*p| p.files().len else 0;
        try self.setStatus("opened {s} ({d} entries)", .{ std.fs.path.basename(root), n });
    }

    fn rebuildRows(self: *App) !void {
        for (self.rows.items) |r| {
            self.alloc.free(r.path);
            self.alloc.free(r.name);
        }
        self.rows.clearRetainingCapacity();
        const p = if (self.proj) |*proj| proj else return;
        for (p.files()) |f| {
            if (f.depth > 0) {
                // Visible only when every ancestor directory is expanded.
                var visible = true;
                var probe: []const u8 = f.path;
                while (std.fs.path.dirname(probe)) |parent| {
                    if (parent.len == 0 or parent.len >= probe.len) break;
                    if (!self.expanded.contains(parent)) {
                        visible = false;
                        break;
                    }
                    probe = parent;
                }
                if (!visible) continue;
            }
            const base = std.fs.path.basename(f.path);
            try self.rows.append(.{
                .path = try self.alloc.dupe(u8, f.path),
                .name = try self.alloc.dupe(u8, if (base.len > 0) base else f.path),
                .is_dir = f.is_dir,
                .depth = f.depth,
                .expanded = self.expanded.contains(f.path),
                .mark = self.git.get(f.path) orelse .none,
            });
        }
        if (self.tree_sel >= self.rows.items.len) self.tree_sel = 0;
    }

    fn refreshGit(self: *App) void {
        var it = self.git.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.git.clearRetainingCapacity();
        const p = if (self.proj) |*proj| proj else return;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const entries = p.gitStatus(arena.allocator()) catch return;
        for (entries) |e| {
            const mark: widgets.GitMark = switch (e.status) {
                .modified => .modified,
                .added => .added,
                .deleted => .deleted,
                .untracked => .untracked,
                .renamed => .modified,
                .conflicted => .conflicted,
            };
            const key = self.alloc.dupe(u8, e.path) catch continue;
            self.git.put(key, mark) catch self.alloc.free(key);
        }
    }

    fn toggleDir(self: *App, path: []const u8) !void {
        if (self.expanded.contains(path)) {
            if (self.expanded.fetchRemove(path)) |kv| self.alloc.free(kv.key);
        } else {
            try self.expanded.put(try self.alloc.dupe(u8, path), {});
        }
        try self.rebuildRows();
    }

    // -----------------------------------------------------------------------
    // Small helpers
    // -----------------------------------------------------------------------

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) !void {
        self.status_msg.clearRetainingCapacity();
        try self.status_msg.writer().print(fmt, args);
        self.frame_dirty = true;
    }

    fn showToast(self: *App, kind: widgets.ToastKind, comptime fmt: []const u8, args: anytype) !void {
        self.toast.clearRetainingCapacity();
        try self.toast.writer().print(fmt, args);
        self.toast_kind = kind;
        self.toast_until = self.tick + 90;
        self.frame_dirty = true;
    }

    fn updateTitle(self: *App) void {
        self.title_buf.clearRetainingCapacity();
        const d = self.activeDoc();
        self.title_buf.writer().print("{s}{s} — Z IDE", .{ if (d.buf.dirty) "*" else "", d.name() }) catch {};
        self.services.setTitle(self.title_buf.items);
    }

    fn saveSessionFile(self: *App) void {
        if (!self.persist or self.root.len == 0) return;
        var s = sess.Session.init(self.alloc);
        defer s.deinit(self.alloc);
        for (self.docs.items) |*d| {
            if (d.buf.path.len == 0) continue;
            const cur = d.ed.cursor();
            s.tabs.append(.{
                .path = self.alloc.dupe(u8, d.buf.path) catch continue,
                .line = cur.line,
                .col = cur.col,
            }) catch {};
        }
        s.active = self.active;
        sess.saveSession(self.alloc, self.root, &s) catch {};
    }

    // -----------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------

    pub fn handleEvent(self: *App, ev: platform.Event) !void {
        self.frame_dirty = true;
        switch (ev) {
            .resize => |s| {
                self.win = s;
                return;
            },
            .tick => |t| {
                try self.onTick(t);
                return;
            },
            .close => {
                try self.requestQuit();
                return;
            },
            .files_dropped => |files| {
                for (files) |f| {
                    if (f.len > 0) self.openPath(f) catch {};
                }
                self.mouse.click = false;
                return;
            },
            .focus => return,
            .mouse_move => |m| {
                self.mouse.pos = .{ .x = m.x, .y = m.y };
                self.hoverAt(m.x, m.y);
                return;
            },
            .mouse_down => |m| {
                self.mouse.pos = .{ .x = m.x, .y = m.y };
                self.mouse.down = true;
                self.mouse.click = true;
                if (m.button == .right) {
                    self.mouse.right_click = true;
                    self.openContextMenu(m.x, m.y);
                    return;
                }
                if (self.ctx != null) {
                    // A left click outside the menu dismisses it.
                    self.ctx = null;
                }
                if (self.layout().status.contains(m.x, m.y)) {
                    var i: usize = 0;
                    while (i < self.status_hit_count) : (i += 1) {
                        if (self.status_hits[i].contains(m.x, m.y)) {
                            if (self.status_cmds[i]) |cmd| _ = try self.runCommand(cmd);
                            return;
                        }
                    }
                    return;
                }
                if (self.docs.items.len > 0) {
                    self.hover_pos = null;
                    self.activeDoc().ed.clearHover();
                }
                return;
            },
            .mouse_up => |m| {
                self.mouse.pos = .{ .x = m.x, .y = m.y };
                self.mouse.down = false;
                self.mouse.click = false;
                return;
            },
            else => {},
        }

        // Esc closes overlays first.
        const is_esc = switch (ev) {
            .key_down => |k| k.key == .esc,
            else => false,
        };
        if (is_esc) {
            if (self.overlay != .none) {
                self.overlay = .none;
                self.frame_dirty = true;
                return;
            }
            if (self.find_open) {
                self.find_open = false;
                self.focus = .editor;
                return;
            }
        }

        if (self.overlay != .none) {
            try self.handleOverlayEvent(ev);
            return;
        }
        if (self.find_open and self.focus == .find) {
            try self.handleFindEvent(ev);
            return;
        }

        switch (ev) {
            .key_down => |k| try self.handleKeyDown(k),
            .key_char => |c| try self.handleKeyChar(c),
            .text => |t| {
                if (self.focus == .editor) {
                    const d = self.activeDoc();
                    try d.ed.insertText(&d.buf, t);
                    self.onDocChanged();
                } else if (self.focus == .panel and self.panel == .terminal) {
                    try self.term_input.insert(t);
                }
            },
            .wheel => |w| try self.handleWheel(w.x, w.y, w.amount),
            else => {},
        }
    }

    fn onTick(self: *App, t: u64) !void {
        self.tick = t;
        for (self.docs.items, 0..) |*d, i| {
            if (d.dirty_tick != 0 and t > d.dirty_tick) {
                d.ed.updateSearch(&d.buf);
                d.dirty_tick = 0;
                self.analyzeDoc(i, true);
            }
        }
        if (self.runner) |*r| {
            const finished = r.poll();
            self.task_status = r.status();
            if (finished) {
                self.rebuildProblems();
                if (self.task_status == .ok) {
                    try self.showToast(.ok, "task finished", .{});
                } else if (self.task_status == .failed) {
                    self.panel = .problems;
                    self.panel_visible = true;
                    try self.showToast(.err, "task failed - see Problems", .{});
                }
            }
        }
        if (self.term) |*term| {
            if (term.poll()) self.frame_dirty = true;
        }
        if (self.toast.items.len > 0 and t > self.toast_until) self.toast.clearRetainingCapacity();
        self.frame_dirty = true;
    }

    fn onDocChanged(self: *App) void {
        const d = self.activeDoc();
        d.dirty_tick = self.tick + 1;
        if (self.headless) {
            self.analyzeDoc(self.active, true);
            d.dirty_tick = 0;
        }
        self.updateTitle();
        self.frame_dirty = true;
    }

    fn handleKeyDown(self: *App, k: platform.KeyEvent) !void {
        if (self.focus == .editor) {
            // Editor-local keys (movement / editing) never reach the command table
            // unless a modifier turns them into a command (Alt+Up, F12, ...).
            const editor_local = switch (k.key) {
                .left, .right, .up, .down, .home, .end, .page_up, .page_down, .backspace, .del, .insert => true,
                .tab => !k.mods.ctrl and !k.mods.alt,
                else => false,
            };
            if (!editor_local) {
                if (cmds.forKey(k)) |c| {
                    _ = try self.runCommand(c);
                    return;
                }
            }
            const d = self.activeDoc();
            const act = try d.ed.handleEvent(.{ .key_down = k }, &d.buf, d.analysis());
            try self.applyEditorAction(act);
            return;
        }
        if (cmds.forKey(k)) |c| {
            _ = try self.runCommand(c);
            return;
        }
        switch (self.focus) {
            .explorer => try self.handleExplorerKey(k),
            .panel => try self.handlePanelKey(k),
            else => {},
        }
    }

    fn handleKeyChar(self: *App, c: platform.CharEvent) !void {
        if (c.mods.ctrl or c.mods.alt) {
            if (cmds.forChar(c.ch, c.mods)) |cmd| {
                _ = try self.runCommand(cmd);
                return;
            }
            if (self.focus == .editor) {
                const d = self.activeDoc();
                const act = try d.ed.handleEvent(.{ .key_char = c }, &d.buf, d.analysis());
                try self.applyEditorAction(act);
            }
            return;
        }
        switch (self.focus) {
            .editor => {
                const d = self.activeDoc();
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c.ch, &buf) catch return;
                try d.ed.insertText(&d.buf, buf[0..n]);
                self.onDocChanged();
            },
            .find => {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c.ch, &buf) catch return;
                try self.find_field.insert(buf[0..n]);
                self.applyFindQuery();
            },
            .panel => {
                if (self.panel != .terminal) return;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c.ch, &buf) catch return;
                try self.term_input.insert(buf[0..n]);
            },
            else => {},
        }
    }

    fn applyEditorAction(self: *App, act: editor_mod.Action) !void {
        switch (act) {
            .none => return,
            .changed => self.onDocChanged(),
            .save => try self.saveDoc(self.active, false),
            .close => self.closeDoc(self.active),
            .undo, .redo => self.onDocChanged(),
            .request_completion => {
                const d = self.activeDoc();
                const cur = d.ed.cursor();
                const arena = d.arena.allocator();
                const text = d.buf.textAlloc(arena) catch return;
                const items = self.analyzer.complete(arena, d.buf.path, text, cur.line, cur.col) catch return;
                // Keep only what the ASCII bitmap font can draw (labels are
                // identifiers; details may carry Chinese descriptions).
                var clean = std.ArrayList(lang.Completion).init(arena);
                for (items) |it| {
                    if (!isAscii(it.label)) continue;
                    var copy = it;
                    if (!isAscii(it.detail)) copy.detail = asciiLine(arena, it.detail) catch "";
                    clean.append(copy) catch break;
                }
                const w = d.buf.wordAt(cur);
                d.ed.setCompletions(clean.items, w.start);
            },
            .request_hover => {
                const d = self.activeDoc();
                const cur = d.ed.cursor();
                const arena = d.arena.allocator();
                const text = d.buf.textAlloc(arena) catch return;
                const info = self.analyzer.hover(arena, d.buf.path, text, cur.line, cur.col) catch return;
                if (info) |h| d.ed.setHover(h.markdown, .{ .line = h.line, .col = h.col });
            },
            .request_definition => try self.gotoDefinition(),
            .request_format => self.formatDoc(self.active),
            .request_find => self.openFindBar(false),
            .find_next => {
                const d = self.activeDoc();
                d.ed.updateSearch(&d.buf);
                d.ed.findNext(&d.buf);
            },
            .find_prev => {
                const d = self.activeDoc();
                d.ed.updateSearch(&d.buf);
                d.ed.findPrev(&d.buf);
            },
            .copy => {
                const d = self.activeDoc();
                if (try d.ed.selectedText(&d.buf, self.alloc)) |txt| {
                    defer self.alloc.free(txt);
                    self.services.clipboardSet(txt);
                    try self.setStatus("copied {d} bytes", .{txt.len});
                }
            },
            .cut => {
                const d = self.activeDoc();
                if (try d.ed.selectedText(&d.buf, self.alloc)) |txt| {
                    defer self.alloc.free(txt);
                    self.services.clipboardSet(txt);
                    try d.ed.insertText(&d.buf, "");
                    self.onDocChanged();
                }
            },
            .paste => {
                const d = self.activeDoc();
                if (self.services.clipboardGet(self.alloc)) |txt| {
                    defer self.alloc.free(txt);
                    try d.ed.insertText(&d.buf, txt);
                    self.onDocChanged();
                }
            },
            .escape => {
                self.find_open = false;
                self.focus = .editor;
            },
        }
    }

    fn handleExplorerKey(self: *App, k: platform.KeyEvent) !void {
        switch (k.key) {
            .up => if (self.tree_sel > 0) {
                self.tree_sel -= 1;
            },
            .down => if (self.tree_sel + 1 < self.rows.items.len) {
                self.tree_sel += 1;
            },
            .right => if (self.tree_sel < self.rows.items.len and self.rows.items[self.tree_sel].is_dir) {
                const p = self.rows.items[self.tree_sel].path;
                if (!self.expanded.contains(p)) try self.toggleDir(p);
            },
            .left => if (self.tree_sel < self.rows.items.len and self.rows.items[self.tree_sel].is_dir) {
                const p = self.rows.items[self.tree_sel].path;
                if (self.expanded.contains(p)) try self.toggleDir(p);
            },
            .enter => try self.activateRow(self.tree_sel),
            else => {},
        }
        self.frame_dirty = true;
    }

    /// `.../zide` -> `.../z` (same directory, so a copied zip of z + zide works).
    fn toolPathNear(alloc: std.mem.Allocator, self_exe: []const u8) ![]u8 {
        const dir = std.fs.path.dirname(self_exe) orelse ".";
        const name = if (@import("builtin").os.tag == .windows) "z.exe" else "z";
        return std.fs.path.join(alloc, &.{ dir, name });
    }

    /// Resolve a project-relative path to an absolute one (caller frees).
    fn absPath(self: *App, alloc: std.mem.Allocator, p: []const u8) ![]u8 {
        if (p.len == 0) return alloc.dupe(u8, p);
        if (std.fs.path.isAbsolute(p) or self.root.len == 0) return alloc.dupe(u8, p);
        return std.fs.path.join(alloc, &.{ self.root, p });
    }

    fn activateRow(self: *App, i: usize) !void {
        if (i >= self.rows.items.len) return;
        const row = self.rows.items[i];
        if (row.is_dir) {
            try self.toggleDir(row.path);
        } else {
            const abs = try self.absPath(self.alloc, row.path);
            defer self.alloc.free(abs);
            try self.openPath(abs);
            self.focus = .editor;
        }
    }

    fn handlePanelKey(self: *App, k: platform.KeyEvent) !void {
        switch (self.panel) {
            .problems => switch (k.key) {
                .up => if (self.problems_sel > 0) {
                    self.problems_sel -= 1;
                },
                .down => if (self.problems_sel + 1 < self.problems.items.len) {
                    self.problems_sel += 1;
                },
                .enter => try self.gotoProblem(self.problems_sel),
                else => {},
            },
            .output => switch (k.key) {
                .up => self.output_first = @max(0, self.output_first - 1),
                .down => self.output_first += 1,
                .page_up => self.output_first = @max(0, self.output_first - 12),
                .page_down => self.output_first += 12,
                else => {},
            },
            .terminal => switch (k.key) {
                .enter => self.submitTerminal(),
                .backspace => self.term_input.backspace(),
                .del => self.term_input.delete(),
                .left => if (self.term_input.caret > 0) {
                    self.term_input.caret -= 1;
                },
                .right => if (self.term_input.caret < self.term_input.items().len) {
                    self.term_input.caret += 1;
                },
                .up => self.output_first = @max(0, self.output_first - 1),
                .down => self.output_first += 1,
                .page_up => self.output_first = @max(0, self.output_first - 12),
                .page_down => self.output_first += 12,
                .esc => self.focus = .editor,
                else => {},
            },
        }
        self.frame_dirty = true;
    }

    fn gotoProblem(self: *App, i: usize) !void {
        if (i >= self.problems.items.len) return;
        const p = self.problems.items[i];
        if (p.path.len > 0) {
            const abs = try self.absPath(self.alloc, p.path);
            defer self.alloc.free(abs);
            self.openPath(abs) catch {};
        }
        const d = self.activeDoc();
        const pos = Pos{ .line = p.line, .col = p.col };
        d.ed.setCursor(&d.buf, pos);
        d.ed.revealPos(&d.buf, pos);
        self.focus = .editor;
        self.frame_dirty = true;
    }

    fn handleWheel(self: *App, x: i32, y: i32, amount: i32) !void {
        const L = self.layout();
        if (L.tabs.contains(x, y)) {
            const max_scroll = @max(0, self.tabs_total_width - L.tabs.w);
            self.tabs_scroll = std.math.clamp(self.tabs_scroll - amount * 24, 0, max_scroll);
            self.frame_dirty = true;
            return;
        }
        if (self.sidebar_visible and L.sidebar.contains(x, y)) {
            self.tree_first = @max(0, self.tree_first - amount * 2);
            return;
        }
        if (self.panel_visible and L.panel.contains(x, y)) {
            if (self.panel == .problems) {
                self.problems_first = @max(0, self.problems_first - amount * 2);
            } else {
                self.output_first = @max(0, self.output_first - amount * 2);
            }
            return;
        }
        if (self.docs.items.len > 0) {
            const d = self.activeDoc();
            d.ed.scrollBy(&d.buf, -amount * 3);
        }
    }

    // -----------------------------------------------------------------------
    // Overlay handling
    // -----------------------------------------------------------------------

    fn openOverlay(self: *App, kind: Overlay) !void {
        self.overlay = kind;
        self.overlay_sel = 0;
        self.overlay_scroll = 0;
        try self.overlay_field.set("");
        self.frame_dirty = true;
    }

    const OverlayItem = struct {
        label: []const u8,
        detail: []const u8 = "",
        shortcut: []const u8 = "",
        cmd: ?cmds.Command = null,
        path: []const u8 = "",
        line: u32 = 0,
        col: u32 = 0,
    };

    fn overlayItems(self: *App, arena: std.mem.Allocator) ![]const OverlayItem {
        var out = std.ArrayList(OverlayItem).init(arena);
        const q = self.overlay_field.items();
        switch (self.overlay) {
            .palette => {
                for (cmds.all()) |m| {
                    if (!cmds.fuzzyMatch(m.label, q)) continue;
                    try out.append(.{ .label = m.label, .detail = m.key, .shortcut = m.key, .cmd = m.cmd });
                }
            },
            .quick_open => {
                if (self.proj) |*p| {
                    for (p.files()) |f| {
                        if (f.is_dir) continue;
                        if (!cmds.fuzzyMatch(f.path, q)) continue;
                        try out.append(.{ .label = f.path, .path = f.path });
                    }
                }
            },
            .symbols => {
                if (self.docs.items.len > 0) {
                    if (self.activeDoc().analysis()) |an| {
                        for (an.symbols) |s| {
                            if (!cmds.fuzzyMatch(s.name, q)) continue;
                            try out.append(.{
                                .label = s.name,
                                .detail = s.detail,
                                .shortcut = @tagName(s.kind),
                                .line = s.line,
                                .col = s.col,
                            });
                        }
                    }
                }
            },
            .find_in_files => {
                if (q.len > 0) {
                    if (self.proj) |*p| {
                        const hits = p.search(arena, q, .{}) catch &[_]project_mod.Hit{};
                        for (hits) |h| {
                            const name = std.fs.path.basename(h.path);
                            const snippet = std.mem.trim(u8, h.text, " \t\r");
                            const label = std.fmt.allocPrint(arena, "{s}:{d}  {s}", .{ name, h.line + 1, snippet }) catch continue;
                            try out.append(.{ .label = label, .detail = h.path, .path = h.path, .line = h.line, .col = h.col });
                        }
                    }
                }
            },
            .goto_line => {},
            else => {},
        }
        return out.toOwnedSlice();
    }

    fn handleOverlayEvent(self: *App, ev: platform.Event) !void {
        if (self.overlay == .confirm_quit) {
            switch (ev) {
                .key_down => |k| switch (k.key) {
                    .enter => {
                        self.overlay = .none;
                        self.running = false;
                    },
                    .esc => self.overlay = .none,
                    else => {},
                },
                .mouse_down => |m| {
                    const box = self.confirmBox();
                    if (box.contains(m.x, m.y)) {
                        self.running = false;
                    } else {
                        self.overlay = .none;
                    }
                    self.mouse.click = false;
                },
                else => {},
            }
            self.frame_dirty = true;
            return;
        }

        switch (ev) {
            .key_down => |k| switch (k.key) {
                .up => self.overlay_sel = @max(0, self.overlay_sel - 1),
                .down => self.overlay_sel += 1,
                .enter => try self.confirmOverlay(),
                .backspace => {
                    self.overlay_field.backspace();
                    self.overlay_sel = 0;
                },
                .del => {
                    self.overlay_field.delete();
                    self.overlay_sel = 0;
                },
                .left => if (self.overlay_field.caret > 0) {
                    self.overlay_field.caret -= 1;
                },
                .right => if (self.overlay_field.caret < self.overlay_field.items().len) {
                    self.overlay_field.caret += 1;
                },
                else => {},
            },
            .text => |t| {
                try self.overlay_field.insert(t);
                self.overlay_sel = 0;
            },
            .key_char => |c| {
                if (c.mods.ctrl or c.mods.alt) return;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c.ch, &buf) catch return;
                try self.overlay_field.insert(buf[0..n]);
                self.overlay_sel = 0;
            },
            .mouse_down => |m| {
                self.mouse.pos = .{ .x = m.x, .y = m.y };
                self.mouse.click = true;
                self.mouse.down = true;
                self.mouse.right_click = m.button == .right;
            },
            .mouse_up => {
                self.mouse.down = false;
                self.mouse.click = false;
            },
            .mouse_move => |m| self.mouse.pos = .{ .x = m.x, .y = m.y },
            else => {},
        }
        self.frame_dirty = true;
    }

    fn confirmOverlay(self: *App) !void {
        switch (self.overlay) {
            .goto_line => {
                const n = std.fmt.parseInt(u32, std.mem.trim(u8, self.overlay_field.items(), " "), 10) catch {
                    self.overlay = .none;
                    return;
                };
                self.overlay = .none;
                const d = self.activeDoc();
                const pos = Pos{ .line = if (n > 0) n - 1 else 0, .col = 0 };
                d.ed.setCursor(&d.buf, pos);
                d.ed.revealPos(&d.buf, pos);
                self.focus = .editor;
            },
            .palette, .quick_open, .symbols, .find_in_files => {
                var arena = std.heap.ArenaAllocator.init(self.alloc);
                defer arena.deinit();
                const items = try self.overlayItems(arena.allocator());
                const idx: usize = @intCast(@max(0, self.overlay_sel));
                if (idx >= items.len) {
                    self.overlay = .none;
                    return;
                }
                const it = items[idx];
                self.overlay = .none;
                self.focus = .editor;
                if (it.cmd) |c| {
                    _ = try self.runCommand(c);
                } else if (it.path.len > 0) {
                    const abs = try self.absPath(self.alloc, it.path);
                    defer self.alloc.free(abs);
                    try self.openPath(abs);
                    const d = self.activeDoc();
                    if (it.line > 0 or it.col > 0) {
                        const pos = Pos{ .line = it.line, .col = it.col };
                        d.ed.setCursor(&d.buf, pos);
                        d.ed.revealPos(&d.buf, pos);
                    }
                } else if (it.line > 0) {
                    const d = self.activeDoc();
                    const pos = Pos{ .line = it.line, .col = it.col };
                    d.ed.setCursor(&d.buf, pos);
                    d.ed.revealPos(&d.buf, pos);
                }
            },
            else => self.overlay = .none,
        }
        self.frame_dirty = true;
    }

    // -----------------------------------------------------------------------
    // Find bar
    // -----------------------------------------------------------------------

    fn openFindBar(self: *App, replace: bool) void {
        self.find_open = true;
        self.find_replace_mode = replace;
        self.focus = .find;
        const d = self.activeDoc();
        if (d.ed.selectedText(&d.buf, self.alloc) catch null) |sel| {
            defer self.alloc.free(sel);
            if (sel.len > 0 and sel.len < 100 and std.mem.indexOfScalar(u8, sel, '\n') == null) {
                self.find_field.set(sel) catch {};
            }
        }
        self.frame_dirty = true;
    }

    fn handleFindEvent(self: *App, ev: platform.Event) !void {
        switch (ev) {
            .text => |t| {
                try self.find_field.insert(t);
                self.applyFindQuery();
            },
            .key_char => |c| {
                if (c.mods.ctrl or c.mods.alt) {
                    if (cmds.forChar(c.ch, c.mods)) |cmd| {
                        _ = try self.runCommand(cmd);
                        return;
                    }
                    return;
                }
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c.ch, &buf) catch return;
                try self.find_field.insert(buf[0..n]);
                self.applyFindQuery();
            },
            .key_down => |k| switch (k.key) {
                .esc => {
                    self.find_open = false;
                    self.focus = .editor;
                },
                .enter => {
                    const d = self.activeDoc();
                    if (k.mods.shift) d.ed.findPrev(&d.buf) else d.ed.findNext(&d.buf);
                },
                .backspace => {
                    self.find_field.backspace();
                    self.applyFindQuery();
                },
                .del => {
                    self.find_field.delete();
                    self.applyFindQuery();
                },
                .left => if (self.find_field.caret > 0) {
                    self.find_field.caret -= 1;
                },
                .right => if (self.find_field.caret < self.find_field.items().len) {
                    self.find_field.caret += 1;
                },
                .up => {
                    // Focus the replace field on Up when in replace mode.
                    if (self.find_replace_mode) self.replace_field.caret = 0;
                },
                else => {},
            },
            .mouse_down => |m| {
                self.mouse.pos = .{ .x = m.x, .y = m.y };
                self.mouse.click = true;
                self.mouse.down = true;
                const bar = self.findBarRect();
                if (!bar.contains(m.x, m.y)) {
                    self.find_open = false;
                    self.focus = .editor;
                }
            },
            .mouse_up => {
                self.mouse.down = false;
                self.mouse.click = false;
            },
            .mouse_move => |m| self.mouse.pos = .{ .x = m.x, .y = m.y },
            else => {},
        }
        self.frame_dirty = true;
    }

    /// Mouse-driven "hover info": only re-queries when the pointer moves onto a
    /// different document position, so scrolling/moving stays cheap.
    fn hoverAt(self: *App, x: i32, y: i32) void {
        if (self.docs.items.len == 0 or self.overlay != .none) return;
        const L = self.layout();
        if (!L.editor.contains(x, y)) {
            if (self.hover_pos != null) {
                self.hover_pos = null;
                self.activeDoc().ed.clearHover();
                self.frame_dirty = true;
            }
            return;
        }
        const d = self.activeDoc();
        const pos = d.ed.posFromPoint(&d.buf, x, y) orelse return;
        if (self.hover_pos) |prev| {
            if (prev.line == pos.line and prev.col == pos.col) return;
        }
        self.hover_pos = pos;
        if (!self.analyzer_ready) return;
        const arena = d.arena.allocator();
        const text = d.buf.textAlloc(arena) catch return;
        const info = self.analyzer.hover(arena, d.buf.path, text, pos.line, pos.col) catch null;
        if (info) |h| {
            // The embedded bitmap font covers ASCII only, so drop non-ASCII from
            // hover text (language services may describe symbols in Chinese).
            const clean = hoverText(arena, h.markdown) catch h.markdown;
            d.ed.setHover(clean, .{ .line = h.line, .col = h.col });
        } else {
            d.ed.clearHover();
        }
        self.frame_dirty = true;
    }

    fn applyFindQuery(self: *App) void {
        const d = self.activeDoc();
        d.ed.findState().setQuery(self.find_field.items()) catch {};
        d.ed.findState().case_sensitive = self.find_case;
        d.ed.updateSearch(&d.buf);
        self.frame_dirty = true;
    }

    // -----------------------------------------------------------------------
    // Commands
    // -----------------------------------------------------------------------

    fn runCommand(self: *App, cmd: cmds.Command) !bool {
        self.frame_dirty = true;
        switch (cmd) {
            .new_file => try self.newUntitled(),
            .open_file => if (self.services.openFile(self.alloc, "Open file")) |p| {
                defer self.alloc.free(p);
                try self.openPath(p);
            },
            .open_folder => if (self.services.pickFolder(self.alloc, "Open folder")) |p| {
                defer self.alloc.free(p);
                try self.openRoot(p);
            },
            .save => try self.saveDoc(self.active, false),
            .save_as => try self.saveDoc(self.active, true),
            .save_all => for (self.docs.items, 0..) |*d, i| {
                if (d.buf.dirty and d.buf.path.len > 0) try self.saveDoc(i, false);
            },
            .close_tab => self.closeDoc(self.active),
            .close_all_tabs => while (self.docs.items.len > 1) self.closeDoc(self.docs.items.len - 1),
            .reload_file => {
                const d = self.activeDoc();
                if (d.buf.path.len > 0) {
                    const fresh = Buffer.loadFile(self.alloc, d.buf.path) catch |e| {
                        try self.setStatus("reload failed: {s}", .{@errorName(e)});
                        return true;
                    };
                    d.buf.deinit();
                    d.buf = fresh;
                    d.ed.setBuffer(&d.buf);
                    self.analyzeActive(true);
                    try self.showToast(.info, "reloaded", .{});
                }
            },
            .quit => try self.requestQuit(),
            .undo, .redo => {
                const d = self.activeDoc();
                if (cmd == .undo) _ = d.buf.undo() else _ = d.buf.redo();
                self.onDocChanged();
            },
            .cut => try self.applyEditorAction(.cut),
            .copy => try self.applyEditorAction(.copy),
            .paste => try self.applyEditorAction(.paste),
            .select_all => {
                const d = self.activeDoc();
                d.ed.selectAll(&d.buf);
            },
            .toggle_comment => {
                const d = self.activeDoc();
                const act = try d.ed.handleEvent(.{ .key_char = .{ .ch = '/', .mods = .{ .ctrl = true } } }, &d.buf, d.analysis());
                try self.applyEditorAction(act);
            },
            .indent, .outdent => {
                const d = self.activeDoc();
                const act = try d.ed.handleEvent(.{ .key_down = .{ .key = .tab, .mods = .{ .shift = cmd == .outdent } } }, &d.buf, d.analysis());
                try self.applyEditorAction(act);
            },
            .format_document => self.formatDoc(self.active),
            .toggle_fold, .fold_all, .unfold_all => {
                const d = self.activeDoc();
                d.ed.refreshFolds(d.analysis());
                switch (cmd) {
                    .toggle_fold => _ = d.ed.toggleFold(d.ed.cursor().line),
                    .fold_all => d.ed.foldAll(),
                    .unfold_all => d.ed.unfoldAll(),
                    else => {},
                }
                self.frame_dirty = true;
            },
            .format_all => for (self.docs.items, 0..) |*d, i| {
                if (std.mem.endsWith(u8, d.buf.path, ".z") or std.mem.endsWith(u8, d.buf.path, ".zui")) self.formatDoc(i);
            },
            .duplicate_line, .move_line_up, .move_line_down => {
                const d = self.activeDoc();
                const k: platform.Key = if (cmd == .move_line_up) .up else .down;
                var mods = platform.Modifiers{ .alt = true };
                if (cmd == .duplicate_line) mods.shift = true;
                const act = try d.ed.handleEvent(.{ .key_down = .{ .key = k, .mods = mods } }, &d.buf, d.analysis());
                try self.applyEditorAction(act);
            },
            .delete_line => {
                const d = self.activeDoc();
                const act = try d.ed.handleEvent(.{ .key_char = .{ .ch = 'k', .mods = .{ .ctrl = true, .shift = true } } }, &d.buf, d.analysis());
                try self.applyEditorAction(act);
            },
            .find => self.openFindBar(false),
            .replace => self.openFindBar(true),
            .find_next => try self.applyEditorAction(.find_next),
            .find_prev => try self.applyEditorAction(.find_prev),
            .find_in_files => try self.openOverlay(.find_in_files),
            .goto_line => try self.openOverlay(.goto_line),
            .goto_definition => try self.gotoDefinition(),
            .find_references => try self.findReferences(),
            .rename_symbol, .document_symbols => try self.openOverlay(.symbols),
            .quick_open => try self.openOverlay(.quick_open),
            .palette => try self.openOverlay(.palette),
            .toggle_sidebar => self.sidebar_visible = !self.sidebar_visible,
            .toggle_panel => self.panel_visible = !self.panel_visible,
            .toggle_output => {
                self.panel = .output;
                self.panel_visible = true;
            },
            .toggle_problems => {
                self.panel = .problems;
                self.panel_visible = true;
            },
            .toggle_terminal => {
                if (self.panel_visible and self.panel == .terminal) {
                    self.panel_visible = false;
                } else {
                    self.panel = .terminal;
                    self.panel_visible = true;
                    self.focus = .panel;
                    const need_start = if (self.term) |*t| !t.running() else true;
                    if (!self.term_started or need_start) self.startTerminalShell();
                }
            },
            .toggle_theme => {
                const next = if (std.mem.eql(u8, self.settings.theme, "dark")) "light" else "dark";
                self.alloc.free(self.settings.theme);
                self.settings.theme = self.alloc.dupe(u8, next) catch try self.alloc.dupe(u8, "dark");
                self.th = Theme.byName(self.settings.theme) orelse Theme.dark();
                try self.showToast(.info, "theme: {s}", .{self.settings.theme});
            },
            .zoom_in => self.settings.font_scale = @min(self.settings.font_scale + 1, 3),
            .zoom_out => self.settings.font_scale = if (self.settings.font_scale > 1) self.settings.font_scale - 1 else 1,
            .zoom_reset => self.settings.font_scale = 1,
            .next_tab => if (self.docs.items.len > 1) {
                self.active = (self.active + 1) % self.docs.items.len;
                self.analyzeActive(true);
            },
            .prev_tab => if (self.docs.items.len > 1) {
                self.active = (self.active + self.docs.items.len - 1) % self.docs.items.len;
                self.analyzeActive(true);
            },
            .focus_editor => self.focus = .editor,
            .focus_explorer => {
                self.sidebar_visible = true;
                self.focus = .explorer;
            },
            .build => try self.startTask(.build),
            .run => try self.startTask(.run),
            .run_tests => try self.startTask(.@"test"),
            .check => try self.startTask(.check),
            .lint => try self.startTask(.lint),
            .stop_task => if (self.runner) |*r| {
                r.cancel();
                try self.showToast(.warn, "task cancelled", .{});
            },
            .clear_output => {
                self.output.clearRetainingCapacity();
                self.output_first = 0;
            },
            .shortcut_help => try self.openOverlay(.shortcuts),
            .about => try self.openOverlay(.about),
        }
        self.frame_dirty = true;
        return true;
    }

    fn formatDoc(self: *App, index: usize) void {
        if (index >= self.docs.items.len) return;
        const d = &self.docs.items[index];
        if (!std.mem.endsWith(u8, d.buf.path, ".z") and !std.mem.endsWith(u8, d.buf.path, ".zui")) {
            self.showToast(.warn, "format: not a .z/.zui file", .{}) catch {};
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const text = d.buf.textAlloc(a) catch return;
        const formatted = self.analyzer.format(a, d.buf.path, text) catch {
            self.showToast(.err, "format failed", .{}) catch {};
            return;
        };
        if (std.mem.eql(u8, formatted, text)) {
            self.showToast(.info, "already formatted", .{}) catch {};
            return;
        }
        d.buf.setText(formatted) catch return;
        self.analyzeDoc(index, true);
        self.showToast(.ok, "formatted {s}", .{d.name()}) catch {};
    }

    fn gotoDefinition(self: *App) !void {
        const d = self.activeDoc();
        const cur = d.ed.cursor();
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const text = d.buf.textAlloc(a) catch return;
        const loc = self.analyzer.definition(a, d.buf.path, text, cur.line, cur.col) catch return;
        if (loc) |l| {
            try self.openPath(l.path);
            const dd = self.activeDoc();
            const pos = Pos{ .line = l.line, .col = l.col };
            dd.ed.setCursor(&dd.buf, pos);
            dd.ed.revealPos(&dd.buf, pos);
        } else {
            try self.showToast(.warn, "no definition found", .{});
        }
    }

    fn findReferences(self: *App) !void {
        const d = self.activeDoc();
        const cur = d.ed.cursor();
        const w = d.buf.wordAt(cur);
        if (w.text.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const refs = self.analyzer.references(arena.allocator(), w.text) catch return;
        self.output.clearRetainingCapacity();
        try self.output.writer().print("references to \"{s}\": {d}\n", .{ w.text, refs.len });
        for (refs) |r| {
            const abs = try self.absPath(self.alloc, r.path);
            defer self.alloc.free(abs);
            try self.output.writer().print("  {s}:{d}:{d}\n", .{ abs, r.line + 1, r.col + 1 });
        }
        self.panel = .output;
        self.panel_visible = true;
        self.output_first = 0;
    }

    fn startTask(self: *App, kind: tasks_mod.TaskKind) !void {
        if (self.runner) |*r| {
            const target = self.taskTarget();
            r.start(kind, target) catch |e| {
                try self.showToast(.err, "cannot start: {s}", .{@errorName(e)});
                return;
            };
            self.panel = .output;
            self.panel_visible = true;
            self.output_first = 0;
            try self.showToast(.info, "{s} started", .{@tagName(kind)});
        }
    }

    fn taskTarget(self: *App) []const u8 {
        const d = self.activeDoc();
        return if (d.buf.path.len > 0) d.buf.path else "";
    }

    fn requestQuit(self: *App) !void {
        var any_dirty = false;
        for (self.docs.items) |*d| {
            if (d.buf.dirty) any_dirty = true;
        }
        if (any_dirty and !self.quit_armed) {
            self.quit_armed = true;
            self.overlay = .confirm_quit;
            self.confirm_msg.clearRetainingCapacity();
            try self.confirm_msg.appendSlice("Discard unsaved changes and exit?");
            return;
        }
        self.saveSessionFile();
        if (self.persist) sess.saveSettings(self.alloc, &self.settings) catch {};
        self.running = false;
    }

    // -----------------------------------------------------------------------
    // Layout
    // -----------------------------------------------------------------------

    const Layout = struct {
        full: Rect,
        menu: Rect,
        tabs: Rect,
        /// Breadcrumb strip above the editor (path > symbol).
        crumb: Rect,
        sidebar: Rect,
        editor: Rect,
        panel: Rect,
        status: Rect,
    };

    fn layout(self: *App) Layout {
        const full = Rect.init(0, 0, @max(self.win.w, 1), @max(self.win.h, 1));
        const top, const after_menu = full.cutTop(bar_h);
        const bottom, const body = after_menu.cutBottom(status_h);
        const side_w: i32 = if (self.sidebar_visible) @min(self.sidebar_width, @divTrunc(body.w, 2)) else 0;
        const panel_h: i32 = if (self.panel_visible) @min(self.panel_height, @divTrunc(body.h * 2, 3)) else 0;
        const side, const main_area = body.cutLeft(side_w);
        const panel_area, const main = main_area.cutBottom(panel_h);
        const t, const after_tabs = main.cutTop(tab_h);
        const crumb, const ed = after_tabs.cutTop(crumb_h);
        return .{
            .full = full,
            .menu = top,
            .tabs = t,
            .crumb = crumb,
            .sidebar = side,
            .editor = ed,
            .panel = panel_area,
            .status = bottom,
        };
    }

    fn findBarRect(self: *App) Rect {
        const L = self.layout();
        const w = @min(@as(i32, 620), @max(@as(i32, 260), L.editor.w - 40));
        return Rect.init(L.editor.right() - w - 20, L.editor.y + 8, w, if (self.find_replace_mode) 62 else 32);
    }

    fn confirmBox(self: *App) Rect {
        const L = self.layout();
        return Rect.init(L.full.x + @divTrunc(L.full.w - 460, 2), L.full.y + @divTrunc(L.full.h - 130, 2), 460, 130);
    }

    // -----------------------------------------------------------------------
    // Draw (immediate mode)
    // -----------------------------------------------------------------------

    pub fn draw(self: *App, c: gfx.Canvas) void {
        self.frame_count += 1;
        self.frame_dirty = false;
        if (self.win.w <= 0 or self.win.h <= 0) return;

        const L = self.layout();
        c.fill(L.full, self.th.bg);

        // Pending interactions, applied after the frame is drawn.
        var pending_cmd: ?cmds.Command = null;
        var pending_goto_problem: ?usize = null;
        var pending_close_tab: ?usize = null;
        var pending_select_tab: ?usize = null;
        var pending_tree_activate: ?usize = null;
        var pending_tree_expand: ?usize = null;
        var pending_split_sidebar = false;
        var pending_split_panel = false;

        var path_pool = std.ArrayList([]u8).init(self.alloc);
        defer {
            for (path_pool.items) |p| self.alloc.free(p);
            path_pool.deinit();
        }

        // ---- sidebar ------------------------------------------------------
        if (self.sidebar_visible and !L.sidebar.isEmpty()) {
            const head, const body = L.sidebar.cutTop(widgets.header_h);
            c.fill(L.sidebar, self.th.bg_panel);
            c.fill(head, self.th.bg_bar);
            const header_title = if (self.root.len > 0) std.fs.path.basename(self.root) else "EXPLORER";
            c.textEllipsized(head.x + pad, metrics.textTop(head.y, head.h, c.textHeight(.{ .bold = true })), header_title, self.th.text_dim, .{ .bold = true }, head.w - 3 * pad);
            // Refresh button (re-scans the project) + entry count, right aligned.
            var cnt_buf: [24]u8 = undefined;
            const cnt = std.fmt.bufPrint(&cnt_buf, "{d}", .{if (self.proj) |*p| p.files().len else 0}) catch "";
            c.textRightVCenter(head, cnt, self.th.text_faint, .{});
            const btn = Rect.init(head.right() - pad - c.textWidth(cnt, .{}) - 24, head.y + 3, 20, head.h - 6);
            self.sidebar_refresh_hit = btn;
            const hot = self.mouse.over(btn);
            if (hot) c.fill(btn, self.th.bg_hover);
            c.textCenter(btn, "R", if (hot) self.th.accent else self.th.text_faint, .{ .bold = true });

            var tree_rows = std.ArrayList(widgets.TreeRow).init(self.alloc);
            defer tree_rows.deinit();
            for (self.rows.items) |r| {
                tree_rows.append(.{
                    .label = r.name,
                    .depth = r.depth,
                    .is_dir = r.is_dir,
                    .expanded = self.expanded.contains(r.path),
                    .mark = r.mark,
                }) catch break;
            }
            const visible = @divTrunc(body.h, row_h);
            if (self.tree_sel < @as(usize, @intCast(@max(0, self.tree_first)))) self.tree_first = @intCast(self.tree_sel);
            if (self.tree_sel >= @as(usize, @intCast(self.tree_first + visible))) {
                self.tree_first = @intCast(@as(i32, @intCast(self.tree_sel)) - visible + 1);
            }
            const sb, const content = body.cutRight(scrollbar_w);
            const hit = widgets.tree(c, content, tree_rows.items, @intCast(self.tree_sel), self.tree_first, self.th, &self.tree_state, self.mouse);
            if (hit.index >= 0) {
                const idx: usize = @intCast(hit.index);
                self.tree_sel = idx;
                self.focus = .explorer;
                if (hit.arrow) {
                    pending_tree_expand = idx;
                } else {
                    pending_tree_activate = idx;
                }
            }
            self.drawScrollbar(c, sb, tree_rows.items.len, @divTrunc(body.h, row_h), &self.tree_first, &self.side_scroll);

            // Splitter between sidebar and editor.
            var pos: i32 = L.sidebar.right();
            if (widgets.splitter(c, L.sidebar, .vertical, &pos, self.th, &self.split_side, self.mouse)) {
                pending_split_sidebar = true;
                self.sidebar_width = @max(120, pos);
            }
        }

        // ---- tab strip ----------------------------------------------------
        {
            var tabs = std.ArrayList(widgets.TabView).init(self.alloc);
            defer tabs.deinit();
            for (self.docs.items) |*d| {
                tabs.append(.{
                    .title = d.name(),
                    .dirty = d.buf.dirty,
                    .closable = true,
                    .icon = if (std.mem.endsWith(u8, d.buf.path, ".z")) self.th.syn_fn else self.th.syn_type,
                }) catch break;
            }
            // Tabs can overflow: lay them out in a virtual strip shifted by
            // `tabs_scroll`, clipped to the visible bar.
            var view = L.tabs;
            view.x -= self.tabs_scroll;
            var lay = widgets.tabLayout(c, view, tabs.items);
            const total: i32 = if (lay.count > 0) lay.rects[lay.count - 1].right() - view.x else 0;
            const max_scroll = @max(0, total - L.tabs.w);
            // Keep the active tab visible even when the strip overflows.
            if (self.active < lay.count) {
                const ar = lay.rects[self.active];
                if (ar.right() > L.tabs.right()) self.tabs_scroll += ar.right() - L.tabs.right();
                if (ar.x < L.tabs.x) self.tabs_scroll -= L.tabs.x - ar.x;
            }
            self.tabs_scroll = std.math.clamp(self.tabs_scroll, 0, max_scroll);
            view.x = L.tabs.x - self.tabs_scroll;
            lay = widgets.tabLayout(c, view, tabs.items);
            c.pushClip(L.tabs);
            const hit = widgets.tabStrip(c, view, tabs.items, self.active, self.th, &self.tab_state, self.mouse);
            c.popClip();
            self.tabs_total_width = total;
            if (hit.index >= 0) {
                const idx: usize = @intCast(hit.index);
                if (hit.close) pending_close_tab = idx else pending_select_tab = idx;
            }
            // Right side of the tab strip: layout toggle buttons.
            const rx = L.tabs.right() - 8;
            _ = rx;
        }

        // ---- breadcrumbs --------------------------------------------------
        if (!L.crumb.isEmpty()) self.drawBreadcrumbs(c, L.crumb);

        // ---- editor -------------------------------------------------------
        if (!L.editor.isEmpty()) {
            const d = self.activeDoc();
            d.ed.setOptions(.{
                .font_scale = self.settings.font_scale,
                .show_line_numbers = self.settings.show_line_numbers,
            });
            d.ed.setFocused(self.focus == .editor);
            c.fill(L.editor, self.th.bg);
            d.ed.draw(c, L.editor, self.th, &d.buf, d.analysis());
            if (d.buf.lineCount() == 1 and d.buf.line(0).len == 0 and !self.find_open) self.drawWelcome(c, L.editor);
        }

        // ---- bottom panel -------------------------------------------------
        if (self.panel_visible and !L.panel.isEmpty()) {
            const ccount = self.counts();
            const head, const body = L.panel.cutTop(panel_head_h);
            c.fill(L.panel, self.th.bg_panel);
            c.fill(head, self.th.bg_bar);
            c.hline(L.panel.x, L.panel.y, L.panel.w, self.th.divider);

            // Panel tabs
            var tx = head.x;
            const panel_tabs = [_]struct { kind: PanelKind, label: []const u8 }{
                .{ .kind = .problems, .label = "PROBLEMS" },
                .{ .kind = .output, .label = "OUTPUT" },
                .{ .kind = .terminal, .label = "TERMINAL" },
            };
            for (panel_tabs) |pt| {
                const w = c.textWidth(pt.label, .{ .bold = true }) + 2 * pad + 8;
                const tr = Rect.init(tx, head.y, w, head.h);
                const active = self.panel == pt.kind;
                if (active) {
                    c.fill(tr, self.th.bg_panel);
                    c.fill(.init(tr.x, tr.bottom() - 2, tr.w, 2), self.th.accent);
                }
                c.textVCenter(.{ .x = tr.x + pad + 4, .y = tr.y, .w = w, .h = tr.h }, pt.label, if (active) self.th.text else self.th.text_dim, .{ .bold = true });
                if (self.mouse.click and self.mouse.over(tr)) {
                    self.panel = pt.kind;
                    if (pt.kind == .terminal) {
                        self.focus = .panel;
                        const need_start = if (self.term) |*t| !t.running() else true;
                        if (!self.term_started or need_start) self.startTerminalShell();
                    }
                }
                tx += w;
            }
            var summary_buf: [96]u8 = undefined;
            const summary = std.fmt.bufPrint(&summary_buf, "{d} error{s}, {d} warning{s}", .{
                ccount.err, plural(ccount.err), ccount.warn, plural(ccount.warn),
            }) catch "";
            c.textRightVCenter(head, summary, if (ccount.err > 0) self.th.err else self.th.text_dim, .{});
            if (self.task_status == .running) {
                c.text(head.x + 300, head.y + @divTrunc(head.h - c.textHeight(.{}), 2), "task running...", self.th.warn, .{});
            }

            switch (self.panel) {
                .problems => {
                    var prow = std.ArrayList(widgets.ProblemRow).init(self.alloc);
                    defer prow.deinit();
                    for (self.problems.items) |p| {
                        const name = if (p.path.len > 0) std.fs.path.basename(p.path) else "untitled";
                        var mbuf = std.ArrayList(u8).init(self.alloc);
                        defer mbuf.deinit();
                        mbuf.writer().print("[{s}] {s}", .{ p.code, p.msg }) catch {};
                        const msg_copy = self.alloc.dupe(u8, mbuf.items) catch continue;
                        path_pool.append(msg_copy) catch {
                            self.alloc.free(msg_copy);
                            continue;
                        };
                        prow.append(.{
                            .severity = p.sev,
                            .file = name,
                            .line = p.line,
                            .message = msg_copy,
                        }) catch {};
                    }
                    const sb, const content = body.cutRight(scrollbar_w);
                    const hit = widgets.problemsList(c, content, prow.items, @intCast(self.problems_sel), self.problems_first, self.th, &self.list_state, self.mouse);
                    if (hit >= 0) pending_goto_problem = @intCast(hit);
                    self.drawScrollbar(c, sb, prow.items.len, @divTrunc(body.h, row_h), &self.problems_first, &self.problem_scroll);
                    if (prow.items.len == 0) {
                        c.text(body.x + pad, metrics.textTop(body.y + pad, row_h, c.textHeight(.{})), "No problems detected. Diagnostics come from the same checker as `z check`.", self.th.text_dim, .{});
                    }
                },
                .terminal => {
                    self.drawTerminal(c, body);
                },
                .output => {
                    // The task runner owns the subprocess log; the app's own
                    // buffer holds results produced in-process (e.g. references).
                    const raw: []const u8 = if (self.runner) |*r| blk: {
                        const o = r.output();
                        break :blk if (o.len > 0) o else self.output.items;
                    } else self.output.items;
                    self.output_lines.clearRetainingCapacity();
                    var it = std.mem.splitScalar(u8, raw, '\n');
                    while (it.next()) |ln| self.output_lines.append(ln) catch break;
                    if (self.output_lines.items.len == 0) {
                        self.output_lines.append("No output yet. Build: Ctrl+Shift+B  Test: Ctrl+Shift+T  Run: F5") catch {};
                    }
                    self.output_scroll.first = self.output_first;

                    const sb, const content = body.cutRight(scrollbar_w);
                    widgetOutput(c, content, self.output_lines.items, self.th, &self.output_scroll);
                    self.output_first = self.output_scroll.first;
                    self.drawScrollbar(c, sb, self.output_lines.items.len, @divTrunc(body.h, row_h), &self.output_first, &self.output_scroll);
                },
            }

            // Horizontal splitter above the panel.
            var pos: i32 = L.panel.y;
            const span = Rect.init(L.panel.x, L.panel.y - 40, L.panel.w, 80);
            if (widgets.splitter(c, span, .horizontal, &pos, self.th, &self.split_panel, self.mouse)) {
                pending_split_panel = true;
                self.panel_height = @max(60, L.panel.bottom() - pos);
            }
        }

        // ---- status bar ---------------------------------------------------
        {
            const d = self.activeDoc();
            const cur = d.ed.cursor();
            const scount = self.counts();
            var left_buf: [512]u8 = undefined;
            const left = std.fmt.bufPrint(&left_buf, "{s}   Ln {d}, Col {d}", .{
                if (d.buf.path.len > 0) d.buf.path else "untitled",
                cur.line + 1,
                cur.col + 1,
            }) catch "";
            var e_buf: [32]u8 = undefined;
            var w_buf: [32]u8 = undefined;
            var segs = [_]widgets.Seg{
                .{ .text = std.fmt.bufPrint(&e_buf, "{d} error{s}", .{ scount.err, plural(scount.err) }) catch "", .dot_color = if (scount.err > 0) self.th.err else self.th.ok },
                .{ .text = std.fmt.bufPrint(&w_buf, "{d} warning{s}", .{ scount.warn, plural(scount.warn) }) catch "", .dot_color = if (scount.warn > 0) self.th.warn else self.th.ok },
                .{ .text = "Spaces: 4" },
                .{ .text = "UTF-8" },
                .{ .text = if (d.buf.eol == .crlf) "CRLF" else "LF" },
                .{ .text = @tagName(lang.langOf(d.buf.path)) },
                .{ .text = self.settings.theme },
                .{ .text = "Z " ++ version },
            };
            widgets.statusBar(c, L.status, left, &segs, self.th);
            // Cache the segment rectangles so a click can act on them. Same
            // helper as the drawing routine => no drift between pixels and hits.
            const lay = widgets.statusBarLayout(c, L.status, &segs);
            self.status_hit_count = lay.count;
            var i: usize = 0;
            while (i < lay.count and i < self.status_hits.len) : (i += 1) {
                self.status_hits[i] = lay.segs[i];
                self.status_cmds[i] = switch (i) {
                    0, 1 => .toggle_problems, // error / warning counters
                    6 => .toggle_theme, // theme name
                    7 => .shortcut_help, // version
                    else => null,
                };
            }
        }

        // ---- menu bar (drawn last so its dropdown covers the content) ------
        // ---- menu bar -----------------------------------------------------
        {
            var menu_items: [6]widgets.Menu = undefined;
            var item_storage: [6][32]widgets.MenuItem = undefined;
            const cats = [_]cmds.Category{ .file, .edit, .search, .view, .build, .help };
            const titles = [_][]const u8{ "File", "Edit", "Search", "View", "Build", "Help" };
            for (cats, 0..) |cat, mi| {
                var n: usize = 0;
                for (cmds.all()) |m| {
                    if (m.category != cat) continue;
                    if (n >= item_storage[mi].len) break;
                    const d = self.activeDoc();
                    const enabled = switch (m.cmd) {
                        .undo => d.buf.canUndo(),
                        .redo => d.buf.canRedo(),
                        .save, .save_as, .close_tab => d.buf.dirty or d.buf.path.len == 0,
                        .find_next, .find_prev => self.find_field.items().len > 0,
                        .stop_task => self.task_status == .running,
                        .reload_file => d.buf.path.len > 0,
                        else => true,
                    };
                    const checked = switch (m.cmd) {
                        .toggle_sidebar => self.sidebar_visible,
                        .toggle_panel => self.panel_visible,
                        else => false,
                    };
                    item_storage[mi][n] = .{
                        .kind = .item,
                        .label = m.label,
                        .shortcut = m.key,
                        .command = @intFromEnum(m.cmd),
                        .enabled = enabled,
                        .checked = checked,
                    };
                    n += 1;
                }
                menu_items[mi] = .{ .label = titles[mi], .items = item_storage[mi][0..n] };
            }
            const hit = widgets.menuBar(c, L.menu, L.full, &menu_items, self.th, &self.menu_state, self.mouse);
            if (hit.command) |v| {
                const cmd: cmds.Command = @enumFromInt(v);
                pending_cmd = cmd;
            }
        }

        // ---- find bar -----------------------------------------------------
        if (self.find_open) self.drawFindBar(c, L.editor);

        // ---- context menu -------------------------------------------------
        if (self.ctx != null) self.drawContextMenu(c, L);

        // ---- overlays -----------------------------------------------------
        if (self.overlay != .none) self.drawOverlay(c, L);

        // ---- toast --------------------------------------------------------
        if (self.toast.items.len > 0) {
            widgets.toast(c, L.full, self.toast.items, self.toast_kind, self.th);
        }

        // ---- apply pending interactions -----------------------------------
        self.mouse.click = false;
        self.mouse.right_click = false;

        if (pending_split_sidebar) self.settings.sidebar_width = self.sidebar_width;
        if (pending_split_panel) self.settings.panel_height = self.panel_height;

        if (pending_tree_expand) |idx| {
            if (idx < self.rows.items.len) {
                const p = self.rows.items[idx].path;
                self.toggleDir(p) catch {};
            }
        }
        if (pending_tree_activate) |idx| {
            self.activateRow(idx) catch {};
        }
        if (pending_close_tab) |idx| self.closeDoc(idx);
        if (pending_select_tab) |idx| {
            if (idx < self.docs.items.len) {
                self.active = idx;
                self.analyzeActive(true);
                self.revealActiveTab(c, L);
            }
        }
        if (pending_goto_problem) |idx| self.gotoProblem(idx) catch {};
        if (pending_cmd) |cmd| {
            _ = self.runCommand(cmd) catch false;
        }
    }

    /// Draw a scrollbar for one list and write back a drag/click the user made.
    /// Terminal panel: scrollback + a single input line at the bottom.
    fn drawTerminal(self: *App, c: gfx.Canvas, body: Rect) void {
        const input_h: i32 = row_h + 4;
        // cutBottom returns {strip, rest}: the input line is the strip.
        const in_row, const out = body.cutBottom(input_h);
        if (self.term) |*t| {
            const raw = t.output();
            self.output_lines.clearRetainingCapacity();
            var it = std.mem.splitScalar(u8, raw, '\n');
            while (it.next()) |ln| self.output_lines.append(ln) catch break;
            if (self.output_lines.items.len == 0) {
                self.output_lines.append("Piped shell (no PTY). Press Ctrl+` or click here, type a command, Enter to run.") catch {};
            }
            const rows = @max(1, @divTrunc(out.h, row_h));
            const total: i32 = @intCast(self.output_lines.items.len);
            if (self.output_first >= total - rows - 1) self.output_first = @max(0, total - rows);
            self.output_scroll.first = self.output_first;
            const sb, const content = out.cutRight(scrollbar_w);
            widgets.outputView(c, content, self.output_lines.items, self.th, &self.output_scroll);
            self.output_first = self.output_scroll.first;
            self.drawScrollbar(c, sb, self.output_lines.items.len, rows, &self.output_first, &self.output_scroll);
        }

        c.fill(in_row, self.th.bg_widget);
        c.hline(in_row.x, in_row.y, in_row.w, self.th.divider);
        const prompt = "$ ";
        c.text(in_row.x + pad, metrics.textTop(in_row.y, in_row.h, c.textHeight(.{})), prompt, self.th.ok, .{ .bold = true });
        const pw = c.textWidth(prompt, .{ .bold = true });
        const field = Rect.init(in_row.x + pad + pw, in_row.y + 2, in_row.w - 2 * pad - pw, in_row.h - 4);
        _ = widgets.textField(c, field, self.term_input.items(), self.term_input.caret, self.th, .{
            .focused = self.focus == .panel and self.panel == .terminal,
            .placeholder = "type a command and press Enter",
        });
    }

    /// Send the current terminal input line to the shell.
    fn submitTerminal(self: *App) void {
        const line = self.term_input.items();
        if (self.term) |*t| {
            t.sendLine(line);
            if (!t.running() and std.mem.trim(u8, line, " ").len > 0) self.startTerminalShell();
        }
        self.term_input.set("") catch {};
        self.panel = .terminal;
        self.panel_visible = true;
        self.frame_dirty = true;
    }

    fn startTerminalShell(self: *App) void {
        if (self.term) |*t| {
            t.start(null) catch return;
            self.term_started = true;
            self.frame_dirty = true;
        }
    }

    fn drawScrollbar(
        self: *App,
        c: gfx.Canvas,
        track: Rect,
        total: usize,
        visible: i32,
        first: *i32,
        st: *widgets.ScrollState,
    ) void {
        if (total == 0 or track.isEmpty()) return;
        st.first = first.*;
        if (st.drag_offset == null and !st.hover) st.first = first.*;
        widgets.scrollbarEx(c, track, visible, @intCast(total), self.th, st, self.mouse);
        if (st.first != first.*) first.* = @max(0, st.first);
    }

    fn openContextMenu(self: *App, x: i32, y: i32) void {
        const L = self.layout();
        const surface: @FieldType(CtxMenu, "surface") = if (self.sidebar_visible and L.sidebar.contains(x, y))
            .tree
        else if (self.panel_visible and L.panel.contains(x, y))
            (if (self.panel == .problems) .problems else .output)
        else if (L.editor.contains(x, y))
            .editor
        else
            return;
        self.ctx = .{ .x = x, .y = y, .surface = surface };
        self.ctx_state.open = 0;
        self.ctx_state.hover_item = -1;
        self.frame_dirty = true;
    }

    /// Items for the current context menu, mapped onto command ids.
    fn contextItems(self: *App, surface: @FieldType(CtxMenu, "surface"), buf: *[8]widgets.MenuItem) []widgets.MenuItem {
        _ = self;
        var n: usize = 0;
        const add = struct {
            fn f(items: []widgets.MenuItem, i: *usize, label: []const u8, key: []const u8, cmd: cmds.Command) void {
                if (i.* >= items.len) return;
                items[i.*] = .{ .label = label, .shortcut = key, .command = @intFromEnum(cmd) };
                i.* += 1;
            }
        }.f;
        switch (surface) {
            .editor => {
                add(buf, &n, "Cut", "Ctrl+X", .cut);
                add(buf, &n, "Copy", "Ctrl+C", .copy);
                add(buf, &n, "Paste", "Ctrl+V", .paste);
                add(buf, &n, "Select All", "Ctrl+A", .select_all);
                add(buf, &n, "Format Document", "Shift+Alt+F", .format_document);
                add(buf, &n, "Go To Definition", "F12", .goto_definition);
                add(buf, &n, "Find References", "Shift+F12", .find_references);
                add(buf, &n, "Toggle Line Comment", "Ctrl+/", .toggle_comment);
            },
            .tree => {
                add(buf, &n, "Open", "Enter", .open_file);
                add(buf, &n, "Refresh Explorer", "", .reload_file);
                add(buf, &n, "Search In Files", "Ctrl+Shift+F", .find_in_files);
            },
            .problems => {
                add(buf, &n, "Go To Problem", "Enter", .toggle_problems);
                add(buf, &n, "Clear Problems", "", .clear_output);
            },
            .output => {
                add(buf, &n, "Clear Output", "", .clear_output);
                add(buf, &n, "Stop Task", "Ctrl+Shift+X", .stop_task);
            },
        }
        return buf[0..n];
    }

    fn drawContextMenu(self: *App, c: gfx.Canvas, L: Layout) void {
        const ctx = self.ctx orelse return;
        var storage: [8]widgets.MenuItem = [_]widgets.MenuItem{.{}} ** 8;
        const items = self.contextItems(ctx.surface, &storage);
        const hit = widgets.contextMenu(c, L.full, .{ .x = ctx.x, .y = ctx.y }, items, self.th, &self.ctx_state, self.mouse);
        if (hit.command) |v| {
            self.ctx = null;
            _ = self.runCommand(@enumFromInt(v)) catch false;
        } else if (hit.dismiss) {
            self.ctx = null;
        }
    }

    /// Keep the active tab inside the visible strip after a tab change.
    fn revealActiveTab(self: *App, c: gfx.Canvas, L: Layout) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var tabs = std.ArrayList(widgets.TabView).init(arena.allocator());
        for (self.docs.items) |*d| {
            tabs.append(.{ .title = d.name(), .dirty = d.buf.dirty }) catch return;
        }
        var view = L.tabs;
        view.x -= self.tabs_scroll;
        const lay = widgets.tabLayout(c, view, tabs.items);
        if (self.active >= lay.count) return;
        const r = lay.rects[self.active];
        if (r.x < L.tabs.x) {
            self.tabs_scroll = @max(0, self.tabs_scroll - (L.tabs.x - r.x));
        } else if (r.right() > L.tabs.right()) {
            self.tabs_scroll += r.right() - L.tabs.right();
        }
    }

    /// Breadcrumbs: `dir / file.z > symbol` for the active document, using the
    /// same 4px grid and baseline as every other bar.
    fn drawBreadcrumbs(self: *App, c: gfx.Canvas, r: Rect) void {
        c.fill(r, self.th.bg_panel);
        c.hline(r.x, r.bottom() - 1, r.w, self.th.divider);
        const d = self.activeDoc();

        var parts: [8][]const u8 = undefined;
        var n: usize = 0;
        if (self.root.len > 0) {
            parts[0] = std.fs.path.basename(self.root);
            if (parts[0].len == 0) parts[0] = self.root;
            n = 1;
        }
        // Project-relative path segments.
        var rel: []const u8 = d.buf.path;
        if (self.root.len > 0 and std.mem.startsWith(u8, rel, self.root)) {
            rel = std.mem.trimLeft(u8, rel[self.root.len..], "/\\");
        }
        var all: [16][]const u8 = undefined;
        var total: usize = 0;
        var it = std.mem.tokenizeAny(u8, rel, "/\\");
        while (it.next()) |seg| {
            if (total == all.len) break;
            all[total] = seg;
            total += 1;
        }
        if (total == 0) {
            all[0] = d.name();
            total = 1;
        }
        // The project root name is already in front of the segments.
        if (n > 0 and total > 0 and std.mem.eql(u8, all[0], parts[0])) {
            total -= 1;
            var j: usize = 0;
            while (j < total) : (j += 1) all[j] = all[j + 1];
        }
        const max_segs: usize = 5 - n;
        if (total > max_segs and max_segs > 1) {
            // Deep path: keep the tail and mark the elision.
            parts[0] = "...";
            n = 1;
            var k = total - (max_segs - 1);
            while (k < total) : (k += 1) {
                parts[n] = all[k];
                n += 1;
            }
        } else {
            for (all[0..total]) |seg| {
                if (n == parts.len) break;
                parts[n] = seg;
                n += 1;
            }
        }
        // Symbol under the caret (nearest enclosing fn/type), if any.
        var sym: ?lang.Symbol = null;
        if (d.analysis()) |an| {
            const cur = d.ed.cursor();
            for (an.symbols) |sy| {
                if (sy.line > cur.line) break;
                switch (sy.kind) {
                    .fn_, .struct_, .class_, .enum_, .interface_, .impl_, .method => sym = sy,
                    else => {},
                }
            }
        }

        var x = r.x + pad;
        const lh = c.textHeight(.{});
        const ty = metrics.textTop(r.y, r.h, lh);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (x > r.right() - pad) return;
            const is_last = i == n - 1;
            const w = c.textWidth(parts[i], .{});
            c.textEllipsized(x, ty, parts[i], if (is_last) self.th.text else self.th.text_dim, .{}, r.right() - x - pad);
            x += w + 2;
            if (!is_last) {
                c.text(x, ty, ">", self.th.text_faint, .{});
                x += 8;
            }
        }
        if (sym) |sy| {
            c.text(x, ty, ">", self.th.text_faint, .{});
            x += 8;
            var buf: [128]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{s}  ({s})", .{ sy.name, @tagName(sy.kind) }) catch sy.name;
            c.textEllipsized(x, ty, label, self.th.syn_fn, .{}, r.right() - x - pad);
        }
    }

    /// Empty-document hint: the first thing a new user sees.
    fn drawWelcome(self: *App, c: gfx.Canvas, area: Rect) void {
        const lines = [_]struct { key: []const u8, text: []const u8 }{
            .{ .key = "Ctrl+Shift+P", .text = "Command palette" },
            .{ .key = "Ctrl+P", .text = "Open file" },
            .{ .key = "Ctrl+Shift+F", .text = "Search in project" },
            .{ .key = "Ctrl+Shift+B", .text = "Build      F5  Run" },
            .{ .key = "F1", .text = "Keyboard shortcuts" },
        };
        const heading = "Z IDE";
        const sub = "The official IDE of the Z language";
        const box_w: i32 = 420;
        const box_h: i32 = 40 + @as(i32, @intCast(lines.len)) * 14 + 16;
        const x = area.x + @divTrunc(area.w - box_w, 2);
        const y = area.y + @divTrunc(area.h - box_h, 3);
        const box = Rect.init(x, y, box_w, box_h);
        c.fill(box, self.th.bg_panel);
        c.frame(box, self.th.border);
        c.text(box.x + 16, box.y + 12, heading, self.th.accent, .{ .bold = true });
        c.text(box.x + 16 + c.textWidth(heading, .{ .bold = true }) + 8, box.y + 12, sub, self.th.text_dim, .{});
        var ry = box.y + 34;
        for (lines) |ln| {
            c.text(box.x + 16, ry, ln.key, self.th.syn_type, .{});
            c.text(box.x + 116, ry, ln.text, self.th.text_dim, .{});
            ry += 14;
        }
    }

    fn drawFindBar(self: *App, c: gfx.Canvas, editor: Rect) void {
        const bar = self.findBarRect();
        // shadow + panel
        c.fill(bar.offset(2, 2), self.th.shadow);
        c.fill(bar, self.th.bg_popup);
        c.frame(bar, self.th.border_focus);

        const q = self.find_field.items();
        const field_r = Rect.init(bar.x + metrics.pad_sm + 2, bar.y + 5, bar.w - 170, 20);
        _ = widgets.textField(c, field_r, q, self.find_field.caret, self.th, .{ .focused = true, .placeholder = "Find" });

        // Buttons (drawn by hand; hits handled on click below).
        const by = bar.y + 6;
        var bx = bar.right() - 10;
        const buttons = [_][]const u8{ "Esc", "v", "^", "Aa" };
        var widths: [4]i32 = undefined;
        var i: usize = buttons.len;
        while (i > 0) {
            i -= 1;
            const w = c.textWidth(buttons[i], .{}) + 10;
            widths[i] = w;
        }
        i = 0;
        var hit_button: ?usize = null;
        while (i < buttons.len) : (i += 1) {
            bx -= widths[i];
            const r = Rect.init(bx, by, widths[i], 18);
            const active = (i == 3 and self.find_case);
            if (self.mouse.over(r)) {
                c.fill(r, self.th.bg_hover);
                if (self.mouse.click) hit_button = i;
            }
            c.textCenter(r, buttons[i], if (active) self.th.accent else self.th.text_dim, .{});
            bx -= 4;
        }
        if (hit_button) |b| {
            switch (b) {
                0 => {
                    self.find_open = false;
                    self.focus = .editor;
                },
                1 => self.applyEditorAction(.find_next) catch {},
                2 => self.applyEditorAction(.find_prev) catch {},
                3 => {
                    self.find_case = !self.find_case;
                    self.applyFindQuery();
                },
                else => {},
            }
        }

        // Hit counter: "3 of 12" right after the input, aligned with the buttons.
        {
            const fs = self.activeDoc().ed.findState();
            var nb: [48]u8 = undefined;
            const label = if (fs.hits.items.len == 0)
                "no results"
            else
                std.fmt.bufPrint(&nb, "{d} of {d}", .{ fs.active + 1, fs.hits.items.len }) catch "";
            const lw = c.textWidth(label, .{});
            c.text(bar.right() - 150 - lw - 8, metrics.textTop(bar.y + 5, 20, c.textHeight(.{})), label, if (fs.hits.items.len == 0) self.th.text_faint else self.th.text_dim, .{});
        }

        if (self.find_replace_mode) {
            const rr = Rect.init(bar.x + metrics.pad_sm + 2, bar.y + 30, bar.w - 170, 20);
            _ = widgets.textField(c, rr, self.replace_field.items(), self.replace_field.caret, self.th, .{ .focused = false, .placeholder = "Replace" });
        }
        _ = editor;
    }

    fn drawOverlay(self: *App, c: gfx.Canvas, L: Layout) void {
        switch (self.overlay) {
            .confirm_quit => {
                const box = self.confirmBox();
                const body = self.confirm_msg.items;
                const buttons = [_][]const u8{ "Discard & Exit", "Cancel" };
                const idx = widgets.modal(c, L.full, "Unsaved changes", body, &buttons, self.th, &self.modal_state, self.mouse);
                if (idx == 0) self.running = false;
                if (idx == 1) self.overlay = .none;
                _ = box;
            },
            .shortcuts => {
                c.fill(L.full, self.th.scrim);
                const box = Rect.init(L.full.x + 40, L.full.y + 30, L.full.w - 80, L.full.h - 70);
                c.fill(box, self.th.bg_popup);
                c.frame(box, self.th.border);
                c.text(box.x + widgets.unit * 2, box.y + widgets.unit * 2, "Keyboard Shortcuts  (Esc to close)", self.th.text, .{ .bold = true });
                var y = box.y + 34;
                for (cmds.all()) |m| {
                    if (m.key.len == 0) continue;
                    c.text(box.x + 16, y, m.key, self.th.accent, .{});
                    c.text(box.x + 150, y, m.label, self.th.text, .{});
                    c.text(box.x + 330, y, @tagName(m.category), self.th.text_dim, .{});
                    y += 13;
                    if (y > box.bottom() - 20) break;
                }
            },
            .about => {
                c.fill(L.full, self.th.scrim);
                const box = Rect.init(L.full.x + @divTrunc(L.full.w - 560, 2), L.full.y + 80, 560, 240);
                c.fill(box, self.th.bg_popup);
                c.frame(box, self.th.border);
                c.text(box.x + 16, box.y + 14, "Z IDE " ++ version, self.th.text, .{ .bold = true });
                const lines = [_][]const u8{
                    "The official IDE of the Z language.",
                    "Single z.exe - Win32 + GDI, zero external dependencies.",
                    "Highlighting, diagnostics, completion and go-to-definition",
                    "reuse the compiler frontend, so the IDE and `z check` agree.",
                    "Esc to close.",
                };
                var y = box.y + 42;
                for (lines) |ln| {
                    c.text(box.x + 16, y, ln, self.th.text_dim, .{});
                    y += 16;
                }
            },
            else => {
                c.fill(L.full, self.th.scrim);
                var arena = std.heap.ArenaAllocator.init(self.alloc);
                defer arena.deinit();
                const a = arena.allocator();
                const items = self.overlayItems(a) catch return;
                var p_items = std.ArrayList(widgets.PaletteItem).init(a);
                for (items) |it| {
                    p_items.append(.{ .label = it.label, .detail = it.detail, .shortcut = it.shortcut }) catch break;
                }
                const res = widgets.palette(c, L.full, self.overlay_field.items(), p_items.items, self.overlay_sel, self.th, &self.palette_state, self.mouse);
                if (res.index >= 0) {
                    self.overlay_sel = res.index;
                    self.confirmOverlay() catch {};
                } else if (self.overlay_sel >= @as(i32, @intCast(p_items.items.len))) {
                    self.overlay_sel = @max(0, @as(i32, @intCast(p_items.items.len)) - 1);
                }
            },
        }
    }
};

/// Turn a language-service hover (markdown, possibly Chinese) into something the
/// embedded ASCII bitmap font can draw: fenced-code markers and backticks go
/// away, non-ASCII runs collapse to a single space, newlines survive.
fn hoverText(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "```")) continue;
        var wrote = false;
        var pending_space = false;
        for (line) |c| {
            if (c == '`') continue;
            if (c >= 0x20 and c < 0x7f) {
                if (pending_space and wrote and out.items[out.items.len - 1] != ' ') try out.append(' ');
                pending_space = false;
                try out.append(c);
                wrote = true;
            } else {
                pending_space = true;
            }
        }
        if (wrote) try out.append('\n');
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') _ = out.pop();
    return out.toOwnedSlice();
}

fn isAscii(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c >= 0x7f) return false;
    }
    return true;
}

/// ASCII-only copy of a single line, non-ASCII runs collapsed to one space.
fn asciiLine(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    var pending_space = false;
    for (s) |c| {
        if (c >= 0x20 and c < 0x7f) {
            if (pending_space and out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(' ');
            pending_space = false;
            try out.append(c);
        } else {
            pending_space = true;
        }
    }
    return out.toOwnedSlice();
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// Local alias so the output panel can call the widget without importing it twice.
fn widgetOutput(c: gfx.Canvas, r: Rect, lines: []const []const u8, th: Theme, st: *widgets.ScrollState) void {
    widgets.outputView(c, r, lines, th, st);
}
